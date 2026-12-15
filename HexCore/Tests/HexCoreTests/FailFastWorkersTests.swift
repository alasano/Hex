import Dependencies
import XCTest
@testable import HexCore

private actor Started {
	private(set) var items: [Int] = []
	func add(_ item: Int) { items.append(item) }
}

private struct Boom: Error {}

final class FailFastWorkersTests: XCTestCase {
	// Catches: a chunk being skipped or fetched twice.
	func testEveryItemRunsOnce() async throws {
		let started = Started()
		try await FailFastWorkers.run(Array(0 ..< 50), workers: 4) { _, item in await started.add(item) }
		let items = await started.items
		XCTAssertEqual(items.sorted(), Array(0 ..< 50))
	}

	// Catches: one failed chunk letting the rest of the model download before the error shows
	// (`waitForAll` waits for every lane, and the queue kept handing out chunks). The other
	// workers only stop when cancelled; the 10 s bound turns a hang into a failure.
	func testAFailureStopsTheOthersAndSurfacesPromptly() async throws {
		let started = Started()
		let start = ContinuousClock.now
		do {
			try await LocalTransform.withTimeout(.seconds(10)) {
				try await FailFastWorkers.run(Array(0 ..< 50), workers: 3) { _, item in
					await started.add(item)
					if item == 1 {
						try await Task.sleep(for: .milliseconds(50))
						throw Boom()
					}
					try await Task.sleep(for: .seconds(3600))  // ends only by cancellation
				}
			}
			XCTFail("expected Boom")
		} catch {
			XCTAssertTrue(error is Boom, "got \(error)")
		}
		XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
		let items = await started.items
		XCTAssertEqual(items.sorted(), [0, 1, 2], "no worker took more work after the failure")
	}

	// Catches: a user cancel being reported as a download error (URLSession throws
	// URLError(.cancelled) from cancelled requests).
	func testCancelSurfacesAsCancellation() async throws {
		let started = Started()
		let run = Task {
			try await FailFastWorkers.run(Array(0 ..< 50), workers: 4) { _, item in
				await started.add(item)
				do {
					try await Task.sleep(for: .seconds(3600))
				} catch {
					throw URLError(.cancelled)
				}
			}
		}
		while await started.items.count < 4 { await Task.yield() }
		run.cancel()
		do {
			try await run.value
			XCTFail("expected cancellation")
		} catch {
			XCTAssertTrue(error is CancellationError, "got \(error)")
		}
		let count = await started.items.count
		XCTAssertEqual(count, 4, "no work started after the cancel")
	}
}
