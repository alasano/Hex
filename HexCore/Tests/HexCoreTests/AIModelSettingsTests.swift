import XCTest
@testable import HexCore

final class AIModelSettingsTests: XCTestCase {
	func testActivePropertiesFollowSelectedProvider() {
		var settings = HexSettings(aiProviderType: .openaiCompatible)
		settings.activeAIModelName = "qwen-3.8-27b"
		settings.activeAIReasoningEffort = "none"

		XCTAssertEqual(settings.aiCompatibleModelName, "qwen-3.8-27b")
		XCTAssertEqual(settings.aiCompatibleReasoningEffort, "none")
		XCTAssertEqual(settings.aiModelName, "gpt-6-luna")
		XCTAssertEqual(settings.aiReasoningEffort, "low")

		settings.aiProviderType = .openai
		XCTAssertEqual(settings.activeAIModelName, "gpt-6-luna")
		XCTAssertEqual(settings.activeAIReasoningEffort, "low")
	}

	func testSwitchingToPresetWithoutCurrentEffortResetsToDefault() {
		var settings = HexSettings(aiProviderType: .openaiCompatible, aiCompatibleModelName: "qwen-3.8-27b", aiCompatibleReasoningEffort: "none")
		settings.activeAIModelName = "gpt-oss-120b"
		XCTAssertEqual(settings.aiCompatibleReasoningEffort, "")
	}

	func testSwitchingToPresetKeepsSupportedEffort() {
		var settings = HexSettings(aiProviderType: .openaiCompatible, aiCompatibleModelName: "qwen-3.8-27b", aiCompatibleReasoningEffort: "low")
		settings.activeAIModelName = "gpt-oss-120b"
		XCTAssertEqual(settings.aiCompatibleReasoningEffort, "low")
	}

	func testCustomModelKeepsAnyEffort() {
		var settings = HexSettings(aiProviderType: .openai, aiReasoningEffort: "max")
		settings.activeAIModelName = "gpt-7-preview"
		XCTAssertEqual(settings.aiModelName, "gpt-7-preview")
		XCTAssertEqual(settings.aiReasoningEffort, "max")
	}

	func testReasoningEffortsRoundTrip() throws {
		let settings = HexSettings(aiReasoningEffort: "none", aiCompatibleReasoningEffort: "medium")
		let decoded = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(settings))
		XCTAssertEqual(decoded.aiReasoningEffort, "none")
		XCTAssertEqual(decoded.aiCompatibleReasoningEffort, "medium")
	}

	func testServiceTierIsPerProviderAndRoundTrips() throws {
		var settings = HexSettings(aiProviderType: .openaiCompatible)
		settings.activeAIServiceTier = "ultrafast"
		XCTAssertEqual(settings.aiCompatibleServiceTier, "ultrafast")
		XCTAssertEqual(settings.aiServiceTier, "", "OpenAI keeps omitting the service tier")

		let decoded = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(settings))
		XCTAssertEqual(decoded.aiCompatibleServiceTier, "ultrafast")
		XCTAssertEqual(decoded.aiServiceTier, "")
	}

	func testRunLocationDefaultsToAPIWithNoLocalModel() {
		let settings = HexSettings()
		XCTAssertEqual(settings.aiRunLocation, .api)
		XCTAssertEqual(settings.aiLocalModelID, "")
	}

	func testSettingsWithoutRunLocationKeysDecodeToDefaults() throws {
		let json = #"{"aiTransformEnabled": true, "aiModelName": "gpt-6-luna"}"#
		let decoded = try JSONDecoder().decode(HexSettings.self, from: Data(json.utf8))
		XCTAssertTrue(decoded.aiTransformEnabled)
		XCTAssertEqual(decoded.aiRunLocation, .api)
		XCTAssertEqual(decoded.aiLocalModelID, "")
	}

	func testRunLocationAndLocalModelRoundTrip() throws {
		let settings = HexSettings(aiRunLocation: .local, aiLocalModelID: "mistral-small-3.2")
		let data = try JSONEncoder().encode(settings)
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)
		XCTAssertEqual(decoded.aiRunLocation, .local)
		XCTAssertEqual(decoded.aiLocalModelID, "mistral-small-3.2")
		XCTAssertEqual(decoded, settings)
	}

	func testRunLocationEncodesAsRawValue() throws {
		let data = try JSONEncoder().encode(HexSettings(aiRunLocation: .local))
		let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
		XCTAssertEqual(object["aiRunLocation"] as? String, "local")
	}
}
