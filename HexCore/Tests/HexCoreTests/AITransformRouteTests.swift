import XCTest
@testable import HexCore

final class AITransformRouteTests: XCTestCase {
	func testAPIIgnoresTheLocalModel() {
		XCTAssertEqual(AITransformRoute(runLocation: .api, localModelID: ""), .api)
		XCTAssertEqual(AITransformRoute(runLocation: .api, localModelID: "gemma4-e4b"), .api)
	}

	func testLocalWithCatalogModel() {
		XCTAssertEqual(AITransformRoute(runLocation: .local, localModelID: "gemma4-e4b"), .local(modelID: "gemma4-e4b"))
		XCTAssertEqual(AITransformRoute(runLocation: .local, localModelID: "mistral-small-3.2"), .local(modelID: "mistral-small-3.2"))
	}

	func testLocalWithEmptyOrUnknownIDIsMissing() {
		XCTAssertEqual(AITransformRoute(runLocation: .local, localModelID: ""), .localModelMissing)
		XCTAssertEqual(AITransformRoute(runLocation: .local, localModelID: "not-a-model"), .localModelMissing)
	}
}
