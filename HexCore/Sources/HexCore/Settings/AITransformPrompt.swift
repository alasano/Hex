import Foundation

/// The wording sent to the model for an AI transform, shared by the API and local paths.
public enum AITransformPrompt {
	/// System/developer instructions that carry the user's custom prompt.
	public static func instructions(customPrompt: String) -> String {
		"""
		Transform the following text according to these instructions:
		\(customPrompt)

		Only output the transformed text, nothing else.
		"""
	}

	/// The user turn that carries the text to transform.
	public static func userInput(text: String) -> String {
		"Rewrite the following text:\n\n\(text)"
	}
}
