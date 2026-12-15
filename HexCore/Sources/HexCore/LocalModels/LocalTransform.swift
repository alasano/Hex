import Foundation

public enum LocalTransformError: Error, Equatable, LocalizedError {
	/// The model produced nothing but whitespace (or only a thinking block).
	case emptyOutput
	/// Generation ran longer than `LocalTransform.generationTimeout`.
	case timedOut

	public var errorDescription: String? {
		switch self {
		case .emptyOutput: return "The local model returned no text"
		case .timedOut: return "The local model took too long to respond"
		}
	}
}

/// Fixed limits and output handling for local AI transforms. No user settings.
public enum LocalTransform {
	public static let maxOutputTokens = 2048
	public static let generationTimeout: Duration = .seconds(60)
	/// A loaded model is released this long after the last transform or preload finishes.
	public static let idleUnloadDelay: Duration = .seconds(600)

	/// The text to paste: thinking blocks removed, trimmed. Throws `emptyOutput` if nothing is left,
	/// so the caller falls back to pasting the original transcript.
	///
	/// Gemma writes thinking as `<|channel>thought ... <channel|>`. Thinking is off, but if a block
	/// appears anyway it is dropped, the same way Gemma's chat template drops it from earlier turns.
	public static func finalOutput(_ raw: String) throws -> String {
		var text = raw
		while let start = text.range(of: "<|channel>") {
			if let end = text.range(of: "<channel|>", range: start.upperBound ..< text.endIndex) {
				text.removeSubrange(start.lowerBound ..< end.upperBound)
			} else {
				// An unterminated block runs to the end: it was cut off mid-thought.
				text.removeSubrange(start.lowerBound ..< text.endIndex)
			}
		}
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { throw LocalTransformError.emptyOutput }
		return trimmed
	}

	/// Runs `operation`, cancelling it and throwing `timedOut` if it hasn't finished after `timeout`.
	public static func withTimeout<T: Sendable>(
		_ timeout: Duration,
		clock: any Clock<Duration> = ContinuousClock(),
		operation: @escaping @Sendable () async throws -> T
	) async throws -> T {
		try await withThrowingTaskGroup(of: T?.self) { group in
			group.addTask { try await operation() }
			group.addTask {
				try await clock.sleep(for: timeout)
				return nil
			}
			defer { group.cancelAll() }
			// The first child to finish decides: a value, an error, or nil for the timer.
			guard let first = try await group.next(), let value = first else {
				throw LocalTransformError.timedOut
			}
			return value
		}
	}
}
