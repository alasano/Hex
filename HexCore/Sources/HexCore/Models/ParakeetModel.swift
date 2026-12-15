import Foundation

/// Known Parakeet Core ML bundles that Hex supports.
public enum ParakeetModel: String, CaseIterable, Sendable {
	case englishV2 = "parakeet-tdt-0.6b-v2-coreml"
	case multilingualV3 = "parakeet-tdt-0.6b-v3-coreml"
	case ultra = "parakeet-ultra-coreml"
	case unifiedEnglish = "parakeet-unified-en-0.6b-coreml"

	/// The identifier used throughout the app: the model's Hugging Face repo name under FluidInference.
	/// FluidAudio before 0.18 also used it as the on-disk folder name.
	public var identifier: String { rawValue }

	/// Whether the model only supports English transcription.
	public var isEnglishOnly: Bool {
		switch self {
		case .englishV2, .unifiedEnglish: return true
		case .multilingualV3, .ultra: return false
		}
	}

	/// Short capability label for UI copy.
	public var capabilityLabel: String {
		isEnglishOnly ? "English" : "Multilingual"
	}

	/// Convenience text for recommendation badges.
	public var recommendationLabel: String {
		isEnglishOnly ? "Recommended (English)" : "Recommended (Multilingual)"
	}
}
