import XCTest
@testable import HexCore

final class AITransformPromptTests: XCTestCase {
	func testInstructionsWording() {
		let expected = "Transform the following text according to these instructions:\nMake it formal.\n\nOnly output the transformed text, nothing else."
		XCTAssertEqual(AITransformPrompt.instructions(customPrompt: "Make it formal."), expected)
	}

	func testInstructionsKeepMultilinePromptVerbatim() {
		let expected = "Transform the following text according to these instructions:\nLine one\nLine two\n\nOnly output the transformed text, nothing else."
		XCTAssertEqual(AITransformPrompt.instructions(customPrompt: "Line one\nLine two"), expected)
	}

	func testUserInputWording() {
		XCTAssertEqual(AITransformPrompt.userInput(text: "hey there"), "Rewrite the following text:\n\nhey there")
	}
}
