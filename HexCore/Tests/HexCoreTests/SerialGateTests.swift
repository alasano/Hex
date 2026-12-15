import XCTest
@testable import HexCore

/// Records what ran, in order.
private actor Events {
	private(set) var log: [String] = []
	func append(_ event: String) { log.append(event) }
}

/// Holds a body until the test opens it.
private actor Latch {
	private var isOpen = false
	private var waiters: [CheckedContinuation<Void, Never>] = []

	func wait() async {
		if isOpen { return }
		await withCheckedContinuation { waiters.append($0) }
	}

	func open() {
		isOpen = true
		waiters.forEach { $0.resume() }
		waiters = []
	}
}

private struct BodyFailed: Error {}

final class SerialGateTests: XCTestCase {
	/// Waits until `count` callers are queued behind the running body. Fails after 2 s, for
	/// example when a caller runs at once instead of queueing.
	private func waitForQueue(_ gate: SerialGate, count: Int, file: StaticString = #filePath, line: UInt = #line) async {
		let deadline = ContinuousClock.now + .seconds(2)
		while await gate.waitingCount != count {
			guard ContinuousClock.now < deadline else {
				XCTFail("Expected \(count) queued callers, found \(await gate.waitingCount)", file: file, line: line)
				return
			}
			await Task.yield()
		}
	}

	func testASecondCallerWaitsForTheFirstBodyToFinish() async throws {
		let gate = SerialGate()
		let events = Events()
		let latch = Latch()

		let first = Task {
			try await gate.run {
				await events.append("first start")
				await latch.wait()
				await events.append("first end")
			}
		}
		while await events.log.isEmpty { await Task.yield() }
		let second = Task {
			try await gate.run { await events.append("second") }
		}
		await waitForQueue(gate, count: 1)
		let whileFirstRuns = await events.log
		XCTAssertEqual(whileFirstRuns, ["first start"])

		await latch.open()
		try await first.value
		try await second.value
		let log = await events.log
		XCTAssertEqual(log, ["first start", "first end", "second"])
	}

	func testWaitersRunInArrivalOrder() async throws {
		let gate = SerialGate()
		let events = Events()
		let latch = Latch()

		let first = Task { try await gate.run { await events.append("1"); await latch.wait() } }
		while await events.log.isEmpty { await Task.yield() }
		let second = Task { try await gate.run { await events.append("2") } }
		await waitForQueue(gate, count: 1)
		let third = Task { try await gate.run { await events.append("3") } }
		await waitForQueue(gate, count: 2)

		await latch.open()
		try await first.value
		try await second.value
		try await third.value
		let log = await events.log
		XCTAssertEqual(log, ["1", "2", "3"])
	}

	func testACancelledWaiterNeverRunsAndPassesTheTurnOn() async throws {
		let gate = SerialGate()
		let events = Events()
		let latch = Latch()

		let first = Task { try await gate.run { await events.append("first start"); await latch.wait() } }
		while await events.log.isEmpty { await Task.yield() }
		let cancelled = Task { try await gate.run { await events.append("cancelled body") } }
		await waitForQueue(gate, count: 1)
		let last = Task { try await gate.run { await events.append("last") } }
		await waitForQueue(gate, count: 2)

		cancelled.cancel()
		await waitForQueue(gate, count: 1) // the cancelled caller left the queue at once

		await latch.open()
		try await first.value
		try await last.value
		do {
			try await cancelled.value
			XCTFail("A cancelled waiter should throw")
		} catch {
			XCTAssertTrue(error is CancellationError)
		}
		let log = await events.log
		XCTAssertEqual(log, ["first start", "last"])
	}

	func testACallerCancelledBeforeArrivingDoesNotRun() async {
		let gate = SerialGate()
		let events = Events()
		let task = Task {
			withUnsafeCurrentTask { $0?.cancel() }
			try await gate.run { await events.append("body") }
		}
		do {
			try await task.value
			XCTFail("A cancelled caller should throw")
		} catch {
			XCTAssertTrue(error is CancellationError)
		}
		let log = await events.log
		XCTAssertEqual(log, [])
		// The gate is free afterwards.
		let next = try? await gate.run { 42 }
		XCTAssertEqual(next, 42)
	}

	func testAThrowingBodyEndsItsTurn() async throws {
		let gate = SerialGate()
		do {
			try await gate.run { throw BodyFailed() }
			XCTFail("The body's error should be thrown")
		} catch {
			XCTAssertTrue(error is BodyFailed)
		}
		let value = try await gate.run { "next" }
		XCTAssertEqual(value, "next")
	}
}
