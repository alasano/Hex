import Foundation

/// Runs `items` through a fixed number of workers that pull from one queue.
///
/// The first failure stops the queue, cancels the other workers and is thrown as soon as they
/// have stopped; nothing further is started. If the calling task is cancelled, the result is
/// `CancellationError`, whatever error the cancelled workers threw (for example
/// `URLError(.cancelled)` from URLSession).
public enum FailFastWorkers {
	public static func run<Item: Sendable>(
		_ items: [Item],
		workers: Int,
		_ body: @escaping @Sendable (_ worker: Int, _ item: Item) async throws -> Void
	) async throws {
		precondition(workers > 0)
		let queue = WorkQueue(items)
		do {
			try await withThrowingTaskGroup(of: Void.self) { group in
				for worker in 0 ..< workers {
					group.addTask {
						while !Task.isCancelled, let item = await queue.next() {
							do {
								try await body(worker, item)
							} catch {
								await queue.stop()
								throw error
							}
						}
					}
				}
				// `next()` throws the first child error at once (unlike `waitForAll()`, which
				// waits for every child). Leaving the closure by throwing cancels the others,
				// and the group waits for them to stop before rethrowing.
				while try await group.next() != nil {}
			}
		} catch {
			if Task.isCancelled { throw CancellationError() }
			throw error
		}
		// Workers check for cancellation between items, so a cancel can also end the run without
		// any worker throwing.
		try Task.checkCancellation()
	}
}

private actor WorkQueue<Item: Sendable> {
	private let items: [Item]
	private var index = 0
	private var stopped = false

	init(_ items: [Item]) { self.items = items }

	func next() -> Item? {
		guard !stopped, index < items.count else { return nil }
		defer { index += 1 }
		return items[index]
	}

	func stop() { stopped = true }
}
