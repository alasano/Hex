import Foundation

public enum LocalModelDownloadError: Error, Equatable, LocalizedError {
	case httpStatus(path: String, status: Int)
	case unexpectedRange(path: String, contentRange: String?)
	case wrongLength(path: String, expected: Int64, received: Int64)

	public var errorDescription: String? {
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

/// What a chunk's response must look like before its bytes are written.
public enum LocalModelDownloadResponse {
	/// A whole file must come back 200. A range must come back 206 with a `Content-Range` of exactly
	/// `bytes <first>-<last>/` for the range asked. Returns the problem, or nil if the response is fine.
	public static func problem(
		status: Int,
		contentRange: String?,
		for chunk: LocalModelDownloadChunk
	) -> LocalModelDownloadError? {
		if chunk.isWholeFile {
			return status == 200 ? nil : .httpStatus(path: chunk.path, status: status)
		}
		guard status == 206 else { return .httpStatus(path: chunk.path, status: status) }
		let expected = "bytes \(chunk.offset)-\(chunk.offset + chunk.length - 1)/"
		guard let contentRange, contentRange.hasPrefix(expected) else {
			return .unexpectedRange(path: chunk.path, contentRange: contentRange)
		}
		return nil
	}
}

/// When a failed chunk request is tried again.
public enum LocalModelDownloadRetry {
	public static let maxAttempts = 3

	/// Only network errors (`URLError`) are retried, never `.cancelled`, and at most
	/// `maxAttempts` attempts in all. `attempt` is the attempt that just failed, from 1.
	public static func shouldRetry(_ error: Error, afterAttempt attempt: Int) -> Bool {
		guard attempt < maxAttempts, let urlError = error as? URLError else { return false }
		return urlError.code != .cancelled
	}

	/// The wait before `attempt` (2 or 3): 2 s, then 8 s, so a short Wi-Fi drop or a sleep/wake
	/// doesn't use up every attempt at once.
	public static func delay(beforeAttempt attempt: Int) -> Duration {
		switch attempt {
		case ...1: return .zero
		case 2: return .seconds(2)
		default: return .seconds(8)
		}
	}
}

/// Requests a URLSession delegate is serving, keyed by task identifier, made safe against a cancel
/// that arrives before the request is registered.
///
/// `cancel` before `register` leaves a marker, and `register` then refuses the job, so the caller
/// finishes its continuation itself instead of waiting for a delegate callback that won't find the
/// job. `cancel` after `register` returns true, and the caller cancels the URL task, whose
/// completion callback finds the job and finishes it.
public final class PendingRequests<Job>: @unchecked Sendable {
	private let lock = NSLock()
	private var jobs: [Int: Job] = [:]
	private var cancelledEarly: Set<Int> = []

	public init() {}

	/// Registers the job. Returns false, and keeps nothing, if `cancel` already ran for this ID.
	public func register(_ id: Int, _ job: Job) -> Bool {
		lock.withLock {
			if cancelledEarly.remove(id) != nil { return false }
			jobs[id] = job
			return true
		}
	}

	/// Returns true if the job is registered (cancel its URL task). Otherwise marks the ID so a
	/// later `register` refuses it.
	public func cancel(_ id: Int) -> Bool {
		lock.withLock {
			if jobs[id] != nil { return true }
			cancelledEarly.insert(id)
			return false
		}
	}

	/// Changes a registered job in place. Returns nil if there is none.
	public func update<R>(_ id: Int, _ change: (inout Job) -> R) -> R? {
		lock.withLock {
			guard var job = jobs[id] else { return nil }
			let result = change(&job)
			jobs[id] = job
			return result
		}
	}

	/// Removes and returns the job, once.
	public func complete(_ id: Int) -> Job? {
		lock.withLock { jobs.removeValue(forKey: id) }
	}
}
