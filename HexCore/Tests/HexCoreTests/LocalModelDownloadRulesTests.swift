import XCTest
@testable import HexCore

final class LocalModelDownloadRulesTests: XCTestCase {
	private let whole = LocalModelDownloadChunk(path: "config.json", offset: 0, length: 100, isWholeFile: true)
	private let range = LocalModelDownloadChunk(path: "model.safetensors", offset: 64, length: 64, isWholeFile: false)

	// MARK: Response check

	// Catches: writing an error page, or a full file, into a file that should get a whole download.
	func testWholeFileNeeds200() {
		XCTAssertNil(LocalModelDownloadResponse.problem(status: 200, contentRange: nil, for: whole))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 206, contentRange: "bytes 0-99/100", for: whole),
		               .httpStatus(path: "config.json", status: 206))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 404, contentRange: nil, for: whole),
		               .httpStatus(path: "config.json", status: 404))
	}

	// Catches: a server that ignores Range (200 with the whole file) being written at the chunk's
	// offset, or a shifted range being accepted.
	func testRangeNeeds206WithExactlyTheAskedRange() {
		XCTAssertNil(LocalModelDownloadResponse.problem(status: 206, contentRange: "bytes 64-127/5146800534", for: range))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 200, contentRange: nil, for: range),
		               .httpStatus(path: "model.safetensors", status: 200))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 206, contentRange: "bytes 65-128/5146800534", for: range),
		               .unexpectedRange(path: "model.safetensors", contentRange: "bytes 65-128/5146800534"))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 206, contentRange: "bytes 64-1270/5146800534", for: range),
		               .unexpectedRange(path: "model.safetensors", contentRange: "bytes 64-1270/5146800534"))
		XCTAssertEqual(LocalModelDownloadResponse.problem(status: 206, contentRange: nil, for: range),
		               .unexpectedRange(path: "model.safetensors", contentRange: nil))
	}

	// MARK: Retry policy

	// Catches: retrying a user cancel, retrying non-network errors, or retrying forever.
	func testOnlyNetworkErrorsAreRetriedAndNeverCancel() {
		let dropped = URLError(.networkConnectionLost)
		XCTAssertTrue(LocalModelDownloadRetry.shouldRetry(dropped, afterAttempt: 1))
		XCTAssertTrue(LocalModelDownloadRetry.shouldRetry(URLError(.timedOut), afterAttempt: 2))
		XCTAssertFalse(LocalModelDownloadRetry.shouldRetry(dropped, afterAttempt: 3), "3 attempts in all")
		for attempt in 1 ... 3 {
			XCTAssertFalse(LocalModelDownloadRetry.shouldRetry(URLError(.cancelled), afterAttempt: attempt))
		}
		XCTAssertFalse(LocalModelDownloadRetry.shouldRetry(CancellationError(), afterAttempt: 1))
		XCTAssertFalse(LocalModelDownloadRetry.shouldRetry(
			LocalModelDownloadError.httpStatus(path: "x", status: 503), afterAttempt: 1))
	}

	// Catches: retries firing immediately, which a short Wi-Fi drop uses up in milliseconds.
	func testRetryDelaysAreTwoThenEightSeconds() {
		XCTAssertEqual(LocalModelDownloadRetry.maxAttempts, 3)
		XCTAssertEqual(LocalModelDownloadRetry.delay(beforeAttempt: 2), .seconds(2))
		XCTAssertEqual(LocalModelDownloadRetry.delay(beforeAttempt: 3), .seconds(8))
	}

	// MARK: Pending requests

	// Catches: a cancel that lands before the job is registered leaving the continuation waiting
	// for a delegate callback that never finds it (a hung download).
	func testCancelBeforeRegisterMakesRegisterRefuse() {
		let requests = PendingRequests<String>()
		XCTAssertFalse(requests.cancel(7), "nothing to cancel yet")
		XCTAssertFalse(requests.register(7, "job"), "the caller must finish the continuation itself")
		XCTAssertNil(requests.complete(7))
	}

	// Catches: a cancel after registration not reaching the URL task, or a job completing twice.
	func testCancelAfterRegisterCancelsTheTaskAndCompletesOnce() {
		let requests = PendingRequests<String>()
		XCTAssertTrue(requests.register(8, "job"))
		XCTAssertTrue(requests.cancel(8))
		XCTAssertEqual(requests.update(8) { job -> Int in job += "!"; return job.count }, 4)
		XCTAssertEqual(requests.complete(8), "job!")
		XCTAssertNil(requests.complete(8))
	}

	// MARK: Stale temporary folders

	// Catches: deleting a running download's folder, or keeping a crashed one's, including when the
	// two URLs differ only by a trailing slash.
	func testStaleFoldersAreTheOnesNoDownloadOwns() {
		let root = URL(fileURLWithPath: "/tmp/llm-tmp", isDirectory: true)
		let owned = root.appendingPathComponent("AAAA", isDirectory: true)
		let listedOwned = URL(fileURLWithPath: "/tmp/llm-tmp/AAAA")
		let crashed = URL(fileURLWithPath: "/tmp/llm-tmp/BBBB")
		XCTAssertNotEqual(owned, listedOwned, "the trailing slash makes the URLs differ")
		XCTAssertEqual(LocalModelStorage.staleTemporaryFolders([listedOwned, crashed], active: [owned]), [crashed])
		XCTAssertEqual(LocalModelStorage.staleTemporaryFolders([listedOwned, crashed], active: []), [listedOwned, crashed])
	}
}
