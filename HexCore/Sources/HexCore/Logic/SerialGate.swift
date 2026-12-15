import Foundation

/// Runs one body at a time, in the order callers arrived.
///
/// - A caller that arrives while a body runs waits for it (and for anyone ahead of it) to finish,
///   then runs its own body. The body should re-check shared state, since earlier bodies may
///   have changed it.
/// - A caller cancelled before its turn throws `CancellationError` and its body never runs. The
///   turn passes to the next caller.
/// - A body that throws still ends its turn.
public actor SerialGate {
	private var busy = false
	private var queue: [Int] = []
	private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
	private var nextID = 0

	public init() {}

	/// Callers waiting for a turn (for tests).
	var waitingCount: Int { queue.count }

	public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
		try await takeTurn()
		defer { endTurn() }
		// Cancelled after its turn was handed over but before it resumed: don't run.
		try Task.checkCancellation()
		return try await body()
	}

	private func takeTurn() async throws {
		if !busy {
			try Task.checkCancellation()
			busy = true
			return
		}
		let id = nextID
		nextID += 1
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				if Task.isCancelled {
					continuation.resume(throwing: CancellationError())
				} else {
					queue.append(id)
					waiters[id] = continuation
				}
			}
		} onCancel: {
			Task { await self.cancelWaiter(id) }
		}
	}

	/// Hands the turn straight to the next waiter (`busy` stays true), or frees the gate.
	private func endTurn() {
		while !queue.isEmpty {
			let id = queue.removeFirst()
			if let next = waiters.removeValue(forKey: id) {
				next.resume()
				return
			}
		}
		busy = false
	}

	private func cancelWaiter(_ id: Int) {
		guard let continuation = waiters.removeValue(forKey: id) else { return }
		queue.removeAll { $0 == id }
		continuation.resume(throwing: CancellationError())
	}
}
