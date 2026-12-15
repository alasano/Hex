import XCTest
@testable import HexCore

final class LocalModelListStateTests: XCTestCase {
	private let gemma = "gemma4-e4b"
	private let mistral = "mistral-small-3.2"

	func testDownloadStartProgressComplete() {
		var state = LocalModelListState()
		state.error = "earlier failure"
		let id = UUID()

		XCTAssertTrue(state.canStartDownload(gemma))
		XCTAssertNil(state.begin(modelID: gemma, id: id))
		XCTAssertTrue(state.isDownloading(gemma))
		XCTAssertNil(state.error, "Starting a download clears the last error")

		state.updateProgress(0.4, for: id)
		XCTAssertEqual(state.activeDownload?.progress, 0.4)
		state.updateProgress(1.7, for: id)
		XCTAssertEqual(state.activeDownload?.progress, 1, "Progress is clamped to 0...1")

		state.complete(id)
		XCTAssertNil(state.activeDownload)
		XCTAssertTrue(state.isDownloaded(gemma))
		XCTAssertFalse(state.canStartDownload(gemma), "A downloaded model has no download action")
	}

	func testSecondDownloadReplacesTheFirstAndDropsItsLateEvents() {
		var state = LocalModelListState()
		let first = UUID()
		let second = UUID()
		state.begin(modelID: gemma, id: first)
		state.updateProgress(0.3, for: first)

		XCTAssertEqual(state.begin(modelID: mistral, id: second), first, "The caller must cancel the first download")
		XCTAssertTrue(state.isDownloading(mistral))
		XCTAssertFalse(state.isDownloading(gemma))
		XCTAssertEqual(state.activeDownload?.progress, 0)

		// Events the first download sends after it was replaced change nothing.
		state.updateProgress(0.9, for: first)
		state.fail(first, message: "cancelled")
		state.complete(first)
		XCTAssertEqual(state.activeDownload?.modelID, mistral)
		XCTAssertEqual(state.activeDownload?.progress, 0)
		XCTAssertNil(state.error)
		XCTAssertFalse(state.isDownloaded(gemma))
	}

	func testCancelReturnsTheActiveDownloadAndShowsNoError() {
		var state = LocalModelListState()
		let id = UUID()
		state.begin(modelID: gemma, id: id)

		XCTAssertEqual(state.cancel(), id)
		XCTAssertNil(state.activeDownload)
		XCTAssertNil(state.error)
		XCTAssertNil(state.cancel(), "Nothing to cancel twice")

		state.complete(id)
		XCTAssertFalse(state.isDownloaded(gemma), "A completion that lands after the cancel is dropped")
	}

	func testFailureShowsOneMessage() {
		var state = LocalModelListState()
		let id = UUID()
		state.begin(modelID: mistral, id: id)
		state.fail(id, message: "The Internet connection appears to be offline.")
		XCTAssertNil(state.activeDownload)
		XCTAssertEqual(state.error, "The Internet connection appears to be offline.")
		XCTAssertFalse(state.isDownloaded(mistral))
		XCTAssertTrue(state.canStartDownload(mistral), "The user can retry")
	}

	func testDeleteAndRefresh() {
		var state = LocalModelListState()
		state.setDownloaded([gemma, mistral])
		state.markDeleted(gemma)
		XCTAssertFalse(state.isDownloaded(gemma))
		XCTAssertTrue(state.isDownloaded(mistral))
		XCTAssertTrue(state.canStartDownload(gemma))

		state.setDownloaded([])
		XCTAssertFalse(state.isDownloaded(mistral))
	}

	func testUnknownModelCannotDownload() {
		XCTAssertFalse(LocalModelListState().canStartDownload("gpt-oss-20b"))
		XCTAssertFalse(LocalModelListState().canStartDownload(""))
	}

	func testReadinessForAPIIgnoresLocalModels() {
		XCTAssertTrue(AITransformReadiness.isReady(runLocation: .api, localModelID: "", downloadedLocalModels: [], hasAPIKey: true))
		XCTAssertFalse(AITransformReadiness.isReady(runLocation: .api, localModelID: gemma, downloadedLocalModels: [gemma], hasAPIKey: false))
	}

	func testReadinessForLocalNeedsTheSelectedModelDownloaded() {
		XCTAssertTrue(AITransformReadiness.isReady(runLocation: .local, localModelID: gemma, downloadedLocalModels: [gemma], hasAPIKey: false))
		XCTAssertFalse(
			AITransformReadiness.isReady(runLocation: .local, localModelID: gemma, downloadedLocalModels: [mistral], hasAPIKey: true),
			"Another downloaded model or an API key doesn't make Local ready"
		)
		XCTAssertFalse(AITransformReadiness.isReady(runLocation: .local, localModelID: "", downloadedLocalModels: [gemma, mistral], hasAPIKey: true))
	}

	func testStaleLocalModelIDCountsAsNoneSelected() {
		let stale = "gpt-oss-20b"
		XCTAssertFalse(
			AITransformReadiness.isReady(runLocation: .local, localModelID: stale, downloadedLocalModels: [stale], hasAPIKey: true),
			"An ID outside the catalog is never ready, even if something claims it is on disk"
		)
		XCTAssertFalse(
			AITransformReadiness.isReady(runLocation: .local, localModelID: stale, downloadedLocalModels: [], hasAPIKey: true)
		)
	}

	func testDownloadIconKeepsAWorkingSelection() {
		var state = LocalModelListState()
		state.setDownloaded([mistral])
		XCTAssertFalse(
			state.downloadSelectsModel(currentSelection: mistral),
			"Downloading Gemma while Mistral is downloaded and selected leaves Mistral selected"
		)
	}

	func testDownloadIconSelectsWhenNothingUsableIsSelected() {
		var state = LocalModelListState()
		state.setDownloaded([mistral])
		XCTAssertTrue(state.downloadSelectsModel(currentSelection: ""), "Nothing selected")
		XCTAssertTrue(state.downloadSelectsModel(currentSelection: "gpt-oss-20b"), "Unknown or stale ID")
		XCTAssertTrue(state.downloadSelectsModel(currentSelection: gemma), "Selected but not downloaded")
	}
}
