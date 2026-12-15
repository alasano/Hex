import Dependencies
import XCTest
@testable import HexCore

final class LocalTransformTests: XCTestCase {
	// Catches: pasting leading/trailing whitespace the model adds around its answer.
	func testFinalOutputIsTrimmed() throws {
		XCTAssertEqual(try LocalTransform.finalOutput("\n  Send me the report by Friday.  \n"), "Send me the report by Friday.")
	}

	// Catches: pasting nothing instead of falling back to the original transcript.
	func testEmptyOrWhitespaceOutputThrows() {
		for raw in ["", "   ", "\n\t\n"] {
			XCTAssertThrowsError(try LocalTransform.finalOutput(raw)) { error in
				XCTAssertEqual(error as? LocalTransformError, .emptyOutput)
			}
		}
	}

	// Catches: Gemma thinking text reaching the pasted result.
	func testThinkingBlocksAreRemoved() throws {
		XCTAssertEqual(
			try LocalTransform.finalOutput("<|channel>thought\nThe user wants a rewrite.<channel|>Send me the report."),
			"Send me the report."
		)
		XCTAssertEqual(try LocalTransform.finalOutput("Answer.<|channel>thought\ncut off mid-"), "Answer.")
		XCTAssertThrowsError(try LocalTransform.finalOutput("<|channel>thought\nonly thinking<channel|>\n")) { error in
			XCTAssertEqual(error as? LocalTransformError, .emptyOutput)
		}
	}

	// Catches: the timeout firing for a generation that finishes in time.
	func testWithTimeoutReturnsTheValue() async throws {
		let clock = TestClock()
		let value = try await LocalTransform.withTimeout(.seconds(60), clock: clock) { 42 }
		XCTAssertEqual(value, 42)
	}

	// Catches: a hung generation blocking the transform forever instead of failing at 60 s.
	func testWithTimeoutThrowsAndCancelsTheOperation() async throws {
		let clock = TestClock()
		let task = Task {
			try await LocalTransform.withTimeout(.seconds(60), clock: clock) {
				try await Task.sleep(for: .seconds(3600))  // real clock: only cancellation ends it
				return "late"
			}
		}
		await Task.megaYield()
		await clock.advance(by: .seconds(59))
		await Task.megaYield()
		await clock.advance(by: .seconds(1))
		do {
			_ = try await task.value
			XCTFail("expected a timeout")
		} catch {
			XCTAssertEqual(error as? LocalTransformError, .timedOut)
		}
	}

	// Catches: generation errors being swallowed or turned into a timeout.
	func testWithTimeoutPassesErrorsThrough() async {
		struct Boom: Error {}
		do {
			_ = try await LocalTransform.withTimeout(.seconds(60), clock: TestClock()) { () async throws -> Int in throw Boom() }
			XCTFail("expected Boom")
		} catch {
			XCTAssertTrue(error is Boom)
		}
	}

	// Catches: the fixed limits drifting from the plan.
	func testFixedLimits() {
		XCTAssertEqual(LocalTransform.maxOutputTokens, 2048)
		XCTAssertEqual(LocalTransform.generationTimeout, .seconds(60))
		XCTAssertEqual(LocalTransform.idleUnloadDelay, .seconds(600))
	}
}
