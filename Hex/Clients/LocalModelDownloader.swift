//
//  LocalModelDownloader.swift
//  Hex
//
//  Downloads a catalog model from Hugging Face with plain URLSession range requests.
//  No MLX and no WhisperKit here.
//

import Foundation
import HexCore

private let logger = HexLog.ai

/// Fetches a model's catalog files into a temporary folder, verifies every SHA-256, then moves
/// the folder into place. Nothing is left in `llm-tmp/` after a failure or a cancel.
///
/// Large files are fetched as parallel 64 MiB ranges. Hugging Face's Xet bridge CDN sends bytes
/// it doesn't have cached at about 3 MB/s per request; parallel requests add up, so `lanes`
/// requests run at once, each lane on its own URLSession so each has its own connection.
struct LocalModelDownloader: Sendable {
	/// Requests in flight at once.
	var lanes = 8

	#if DEBUG
	/// Runs on the temporary folder after the last byte arrives and before verification.
	/// The Debug harness uses it to corrupt a file and check that verification rejects it.
	var beforeVerify: (@Sendable (URL) throws -> Void)?
	#endif

	/// Downloads `model` into `LocalModelStorage.modelFolder(for:in: base)`.
	func download(
		_ model: LocalModel,
		base: URL,
		temporaryFolder: URL,
		progress: @escaping @Sendable (Progress) -> Void
	) async throws {
		let fm = FileManager.default
		let finalFolder = LocalModelStorage.modelFolder(for: model, in: base)
		let start = Date()
		logger.notice("Local model download started: \(model.id, privacy: .public), \(model.totalBytes) bytes, \(lanes) lanes")
		do {
			try fm.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
			// Create every file at its final size so chunks can be written in place, in any order.
			for file in model.files {
				let url = temporaryFolder.appendingPathComponent(file.path)
				try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
				guard fm.createFile(atPath: url.path, contents: nil) else {
					throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
				}
				let handle = try FileHandle(forWritingTo: url)
				try handle.truncate(atOffset: UInt64(file.size))
				try handle.close()
			}

			let counter = ProgressCounter(total: model.totalBytes, report: progress)
			try await fetchAll(model, into: temporaryFolder, counter: counter)
			let downloadSeconds = Date().timeIntervalSince(start)
			let megabytesPerSecond = Double(model.totalBytes) / max(downloadSeconds, 0.001) / 1_000_000
			logger.notice("Local model download finished: \(model.id, privacy: .public) in \(String(format: "%.1f", downloadSeconds), privacy: .public) s (\(String(format: "%.1f", megabytesPerSecond), privacy: .public) MB/s)")

			#if DEBUG
			try beforeVerify?(temporaryFolder)
			#endif

			let verifyStart = Date()
			try LocalModelStorage.verify(model, in: temporaryFolder)
			logger.notice("Local model verified: \(model.id, privacy: .public), \(model.files.count) files in \(String(format: "%.1f", Date().timeIntervalSince(verifyStart)), privacy: .public) s")

			try Task.checkCancellation()
			if fm.fileExists(atPath: finalFolder.path) {
				try fm.removeItem(at: finalFolder)
			}
			try fm.createDirectory(at: finalFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
			try fm.moveItem(at: temporaryFolder, to: finalFolder)
			counter.finish()
		} catch {
			try? fm.removeItem(at: temporaryFolder)
			if error is CancellationError || (error as? URLError)?.code == .cancelled {
				logger.notice("Local model download cancelled: \(model.id, privacy: .public)")
				throw CancellationError()
			}
			logger.error("Local model download failed: \(model.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
			throw error
		}
	}

	// MARK: - Chunks

	/// One lane per worker. The first failed chunk stops the queue and cancels the other lanes
	/// (`FailFastWorkers`), so a failure surfaces without downloading the rest of the model.
	private func fetchAll(_ model: LocalModel, into folder: URL, counter: ProgressCounter) async throws {
		let laneSessions = (0 ..< lanes).map { _ in DownloadLane() }
		defer { laneSessions.forEach { $0.invalidate() } }
		try await FailFastWorkers.run(LocalModelDownloadPlan.chunks(for: model.files), workers: lanes) { worker, chunk in
			try await fetch(chunk, of: model, into: folder, lane: laneSessions[worker], counter: counter)
		}
	}

	private func fetch(
		_ chunk: LocalModelDownloadChunk,
		of model: LocalModel,
		into folder: URL,
		lane: DownloadLane,
		counter: ProgressCounter
	) async throws {
		var request = URLRequest(url: LocalModelDownloadPlan.url(for: chunk.path, of: model))
		request.cachePolicy = .reloadIgnoringLocalCacheData
		if !chunk.isWholeFile {
			request.setValue(LocalModelDownloadPlan.rangeHeader(for: chunk), forHTTPHeaderField: "Range")
		}
		let file = folder.appendingPathComponent(chunk.path)
		var attempt = 1
		while true {
			try Task.checkCancellation()
			do {
				try await lane.fetch(request, chunk: chunk, into: file, counter: counter)
				return
			} catch where LocalModelDownloadRetry.shouldRetry(error, afterAttempt: attempt) {
				attempt += 1
				let delay = LocalModelDownloadRetry.delay(beforeAttempt: attempt)
				logger.notice("Local model chunk \(chunk.path, privacy: .public) at \(chunk.offset) failed (\(error.localizedDescription, privacy: .public)); attempt \(attempt) in \(delay.components.seconds) s")
				try await Task.sleep(for: delay)  // cancellable
			}
		}
	}
}

// MARK: - Helpers

/// Counts bytes written across all lanes and reports progress at most ten times a second.
private final class ProgressCounter: @unchecked Sendable {
	private let lock = NSLock()
	private let progress: Progress
	private let report: @Sendable (Progress) -> Void
	private var completed: Int64 = 0
	private var lastReport = Date.distantPast

	init(total: Int64, report: @escaping @Sendable (Progress) -> Void) {
		self.progress = Progress(totalUnitCount: total)
		self.report = report
	}

	/// `delta` is negative when a failed attempt's bytes are written again.
	func add(_ delta: Int64) {
		lock.lock()
		completed += delta
		let now = Date()
		let due = now.timeIntervalSince(lastReport) >= 0.1
		if due {
			lastReport = now
			progress.completedUnitCount = completed
		}
		lock.unlock()
		if due { report(progress) }
	}

	func finish() {
		lock.lock()
		progress.completedUnitCount = progress.totalUnitCount
		lock.unlock()
		report(progress)
	}
}

/// One connection's worth of requests: a URLSession whose delegate writes response bytes
/// straight into the chunk's place in the file.
private final class DownloadLane: NSObject, URLSessionDataDelegate, @unchecked Sendable {
	private struct Job {
		let chunk: LocalModelDownloadChunk
		let handle: FileHandle
		let counter: ProgressCounter
		let continuation: CheckedContinuation<Void, Error>
		var received: Int64 = 0
		var failure: Error?
	}

	private let jobs = PendingRequests<Job>()
	private var session: URLSession!

	override init() {
		super.init()
		let configuration = URLSessionConfiguration.ephemeral
		configuration.urlCache = nil
		configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
		configuration.timeoutIntervalForRequest = 60
		let queue = OperationQueue()
		queue.maxConcurrentOperationCount = 1
		session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
	}

	func invalidate() {
		session.invalidateAndCancel()
	}

	/// The job is registered before the URL task is resumed. A cancel that arrives before that
	/// leaves a marker in `jobs`, `register` refuses the job, and the continuation is resumed here
	/// with `CancellationError`. A cancel after registration cancels the URL task, and the delegate's
	/// completion callback finds the job and resumes it. Either way the continuation resumes once.
	func fetch(_ request: URLRequest, chunk: LocalModelDownloadChunk, into file: URL, counter: ProgressCounter) async throws {
		let handle = try FileHandle(forWritingTo: file)
		defer { try? handle.close() }
		let task = session.dataTask(with: request)
		let id = task.taskIdentifier
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				let job = Job(chunk: chunk, handle: handle, counter: counter, continuation: continuation)
				guard jobs.register(id, job) else {
					continuation.resume(throwing: CancellationError())
					return
				}
				task.resume()
			}
		} onCancel: {
			if jobs.cancel(id) { task.cancel() }
		}
	}

	// MARK: URLSessionDataDelegate

	func urlSession(
		_: URLSession,
		dataTask: URLSessionDataTask,
		didReceive response: URLResponse,
		completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
	) {
		let http = response as? HTTPURLResponse
		let accepted = jobs.update(dataTask.taskIdentifier) { job -> Bool in
			job.failure = LocalModelDownloadResponse.problem(
				status: http?.statusCode ?? -1,
				contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
				for: job.chunk)
			return job.failure == nil
		}
		completionHandler(accepted == true ? .allow : .cancel)
	}

	func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		let written = jobs.update(dataTask.taskIdentifier) { job -> (ProgressCounter, Bool)? in
			guard job.failure == nil else { return nil }
			do {
				guard job.received + Int64(data.count) <= job.chunk.length else {
					throw LocalModelDownloadError.wrongLength(
						path: job.chunk.path, expected: job.chunk.length, received: job.received + Int64(data.count))
				}
				try job.handle.seek(toOffset: UInt64(job.chunk.offset + job.received))
				try job.handle.write(contentsOf: data)
				job.received += Int64(data.count)
				return (job.counter, true)
			} catch {
				job.failure = error
				return (job.counter, false)
			}
		}
		guard let (counter, ok) = written ?? nil else { return }
		if ok {
			counter.add(Int64(data.count))
		} else {
			dataTask.cancel()
		}
	}

	func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard let job = jobs.complete(task.taskIdentifier) else { return }
		// A failed attempt's bytes will be written again: take them back out of the progress.
		if let failure = job.failure ?? error {
			job.counter.add(-job.received)
			job.continuation.resume(throwing: failure)
		} else if job.received != job.chunk.length {
			job.counter.add(-job.received)
			job.continuation.resume(throwing: LocalModelDownloadError.wrongLength(
				path: job.chunk.path, expected: job.chunk.length, received: job.received))
		} else {
			job.continuation.resume()
		}
	}
}
