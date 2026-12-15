import XCTest
@testable import HexCore

final class ParakeetModelTests: XCTestCase {
	func testIDsAndOrder() {
		XCTAssertEqual(ParakeetModel.allCases.map(\.identifier), [
			"parakeet-tdt-0.6b-v2-coreml",
			"parakeet-tdt-0.6b-v3-coreml",
			"parakeet-ultra-coreml",
			"parakeet-unified-en-0.6b-coreml",
		])
	}

	func testIDsRoundTrip() {
		for model in ParakeetModel.allCases {
			XCTAssertEqual(ParakeetModel(rawValue: model.identifier), model)
		}
		XCTAssertNil(ParakeetModel(rawValue: "openai_whisper-tiny"))
	}

	func testEnglishOnlyModels() {
		XCTAssertEqual(ParakeetModel.allCases.filter(\.isEnglishOnly), [.englishV2, .unifiedEnglish])
	}

	func testCapabilityLabelsFollowEnglishOnly() {
		XCTAssertEqual(ParakeetModel.englishV2.capabilityLabel, "English")
		XCTAssertEqual(ParakeetModel.multilingualV3.capabilityLabel, "Multilingual")
		XCTAssertEqual(ParakeetModel.ultra.capabilityLabel, "Multilingual")
		XCTAssertEqual(ParakeetModel.unifiedEnglish.capabilityLabel, "English")
	}

	/// The Settings list comes from the app's models.json. Every Parakeet model needs a row there, with the
	/// language label its capability says; otherwise it can't be picked or shows the wrong language.
	func testCuratedListHasARowForEveryParakeetModel() throws {
		let url = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent() // HexCoreTests
			.deletingLastPathComponent() // Tests
			.deletingLastPathComponent() // HexCore
			.deletingLastPathComponent() // repo root
			.appendingPathComponent("Hex/Resources/Data/models.json")
		struct Row: Decodable {
			let internalName: String
			let size: String
		}
		let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: url))
		let parakeetRows = rows.filter { $0.internalName.hasPrefix("parakeet-") }

		XCTAssertEqual(parakeetRows.map(\.internalName), ParakeetModel.allCases.map(\.identifier))
		for row in parakeetRows {
			let model = try XCTUnwrap(ParakeetModel(rawValue: row.internalName))
			XCTAssertEqual(row.size, model.capabilityLabel, row.internalName)
		}
	}
}
