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

enum LocalModelDownloadError: Error, LocalizedError {
	case httpStatus(path: String, status: Int)
	case unexpectedRange(path: String, contentRange: String?)
	case wrongLength(path: String, expected: Int64, received: Int64)

	var errorDescription: String? {
		switch self {
		case let .httpStatus(path, status):
			return "Download of \(path) failed (HTTP \(status))"
		case let .unexpectedRange(path, contentRange):
			return "Download of \(path) returned the wrong byte range (\(contentRange ?? "none"))"
		case let .wrongLength(path, expected, received):
			return "Download of \(path) returned \(received) bytes, expected \(expected)"
		}
	}
}

/// Fetches a model's catalog files into a temporary folder, verifies every SHA-256, then moves
/// the folder into place. Nothing is left in `llm-tmp/` after a failure or a cancel.
///
/// Large files are fetched as parallel 64 MiB ranges. Hugging Face's Xet bridge CDN sends bytes
/// it doesn't have cached at about 3 MB/s per request; parallel requests add up, so `lanes`
/// requests run at once, each lane on its own URLSession so each has its own connection.
struct LocalModelDownloader: Sendable {
	/// Requests in flight at once.
	var lanes = 8
	/// Attempts per chunk before the download fails. Retries cover dropped connections only.
	var attemptsPerChunk = 3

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

	private func fetchAll(_ model: LocalModel, into folder: URL, counter: ProgressCounter) async throws {
		let queue = ChunkQueue(LocalModelDownloadPlan.chunks(for: model.files))
		try await withThrowingTaskGroup(of: Void.self) { group in
			for _ in 0 ..< lanes {
				group.addTask {
					let lane = DownloadLane()
					defer { lane.invalidate() }
					while let chunk = await queue.next() {
						try await fetch(chunk, of: model, into: folder, lane: lane, counter: counter)
					}
				}
			}
			// The first failure cancels the other lanes.
			try await group.waitForAll()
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
			} catch let error as URLError where error.code != .cancelled && attempt < attemptsPerChunk {
				logger.notice("Local model chunk retry \(attempt) for \(chunk.path, privacy: .public) at \(chunk.offset): \(error.localizedDescription, privacy: .public)")
				attempt += 1
			}
		}
	}
}

// MARK: - Helpers

/// Hands out chunks to lanes in plan order.
private actor ChunkQueue {
	private var chunks: [LocalModelDownloadChunk]
	private var index = 0
	init(_ chunks: [LocalModelDownloadChunk]) { self.chunks = chunks }
	func next() -> LocalModelDownloadChunk? {
		guard index < chunks.count else { return nil }
		defer { index += 1 }
		return chunks[index]
	}
}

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

	private let lock = NSLock()
	private var jobs: [Int: Job] = [:]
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

	func fetch(_ request: URLRequest, chunk: LocalModelDownloadChunk, into file: URL, counter: ProgressCounter) async throws {
		let handle = try FileHandle(forWritingTo: file)
		defer { try? handle.close() }
		let task = session.dataTask(with: request)
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				lock.lock()
				jobs[task.taskIdentifier] = Job(chunk: chunk, handle: handle, counter: counter, continuation: continuation)
				lock.unlock()
				task.resume()
			}
		} onCancel: {
			task.cancel()
		}
	}

	// MARK: URLSessionDataDelegate

	func urlSession(
		_: URLSession,
		dataTask: URLSessionDataTask,
		didReceive response: URLResponse,
		completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
	) {
		lock.lock()
		guard var job = jobs[dataTask.taskIdentifier] else {
			lock.unlock()
			completionHandler(.cancel)
			return
		}
		let failure = Self.check(response, for: job.chunk)
		job.failure = failure
		jobs[dataTask.taskIdentifier] = job
		lock.unlock()
		completionHandler(failure == nil ? .allow : .cancel)
	}

	func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		lock.lock()
		guard var job = jobs[dataTask.taskIdentifier], job.failure == nil else {
			lock.unlock()
			return
		}
		do {
			guard job.received + Int64(data.count) <= job.chunk.length else {
				throw LocalModelDownloadError.wrongLength(
					path: job.chunk.path, expected: job.chunk.length, received: job.received + Int64(data.count))
			}
			try job.handle.seek(toOffset: UInt64(job.chunk.offset + job.received))
			try job.handle.write(contentsOf: data)
			job.received += Int64(data.count)
		} catch {
			job.failure = error
			dataTask.cancel()
		}
		jobs[dataTask.taskIdentifier] = job
		let counter = job.counter
		let failed = job.failure != nil
		lock.unlock()
		if !failed { counter.add(Int64(data.count)) }
	}

	func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		lock.lock()
		guard let job = jobs.removeValue(forKey: task.taskIdentifier) else {
			lock.unlock()
			return
		}
		lock.unlock()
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

	/// A whole file must come back 200; a range must come back 206 with exactly the asked range.
	private static func check(_ response: URLResponse, for chunk: LocalModelDownloadChunk) -> Error? {
		guard let http = response as? HTTPURLResponse else {
			return LocalModelDownloadError.httpStatus(path: chunk.path, status: -1)
		}
		if chunk.isWholeFile {
			return http.statusCode == 200 ? nil : LocalModelDownloadError.httpStatus(path: chunk.path, status: http.statusCode)
		}
		guard http.statusCode == 206 else {
			return LocalModelDownloadError.httpStatus(path: chunk.path, status: http.statusCode)
		}
		let contentRange = http.value(forHTTPHeaderField: "Content-Range")
		let expected = "bytes \(chunk.offset)-\(chunk.offset + chunk.length - 1)/"
		guard contentRange?.hasPrefix(expected) == true else {
			return LocalModelDownloadError.unexpectedRange(path: chunk.path, contentRange: contentRange)
		}
		return nil
	}
}
