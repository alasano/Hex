import XCTest
@testable import HexCore

final class LocalModelCatalogTests: XCTestCase {
	func testCatalogHasTheTwoModelsInOrder() {
		XCTAssertEqual(LocalModelCatalog.models.map(\.id), ["gemma4-e4b", "mistral-small-3.2"])
	}

	func testIDsAreUnique() {
		let ids = LocalModelCatalog.models.map(\.id)
		XCTAssertEqual(Set(ids).count, ids.count)
	}

	func testEntriesAreComplete() {
		let hex = CharacterSet(charactersIn: "0123456789abcdef")
		for model in LocalModelCatalog.models {
			XCTAssertEqual(model.revision.count, 40, "\(model.id) revision must be a full commit hash")
			XCTAssertTrue(model.revision.unicodeScalars.allSatisfy(hex.contains), "\(model.id) revision must be lowercase hex")
			XCTAssertTrue(model.files.contains { $0.path.hasSuffix(".safetensors") }, "\(model.id) needs weights")
			XCTAssertFalse(model.repo.isEmpty)
			XCTAssertFalse(model.displayName.isEmpty)
			XCTAssertTrue((1...5).contains(model.accuracyStars))
			XCTAssertTrue((1...5).contains(model.speedStars))
			XCTAssertEqual(Set(model.files.map(\.path)).count, model.files.count, "\(model.id) lists a file twice")
			for file in model.files {
				XCTAssertEqual(file.sha256.count, 64, "\(model.id)/\(file.path) SHA-256 length")
				XCTAssertTrue(file.sha256.unicodeScalars.allSatisfy(hex.contains), "\(model.id)/\(file.path) SHA-256 must be lowercase hex")
				XCTAssertGreaterThan(file.size, 0, "\(model.id)/\(file.path) size")
			}
		}
	}

	func testTotalBytesIsTheSumOfFileSizes() {
		for model in LocalModelCatalog.models {
			XCTAssertEqual(model.totalBytes, model.files.reduce(0) { $0 + $1.size }, model.id)
		}
	}

	func testLookupByID() throws {
		XCTAssertEqual(LocalModelCatalog.model(id: "gemma4-e4b")?.displayName, "Gemma 4 E4B")
		XCTAssertEqual(LocalModelCatalog.model(id: "mistral-small-3.2")?.displayName, "Mistral Small 3.2")
		XCTAssertNil(LocalModelCatalog.model(id: ""))
		XCTAssertNil(LocalModelCatalog.model(id: "gpt-oss-20b"))
	}

	func testCuratedStarsAndStopTokens() throws {
		let gemma = try XCTUnwrap(LocalModelCatalog.model(id: "gemma4-e4b"))
		XCTAssertEqual(gemma.accuracyStars, 3)
		XCTAssertEqual(gemma.speedStars, 5)
		XCTAssertEqual(gemma.extraEOSTokens, ["<turn|>"])
		let mistral = try XCTUnwrap(LocalModelCatalog.model(id: "mistral-small-3.2"))
		XCTAssertEqual(mistral.accuracyStars, 5)
		XCTAssertEqual(mistral.speedStars, 3)
		XCTAssertEqual(mistral.extraEOSTokens, [])
	}
}
