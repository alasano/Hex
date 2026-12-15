import Foundation

/// A file of a local model, pinned by size and SHA-256.
public struct LocalModelFile: Equatable, Sendable {
	/// Path relative to the model folder, also the path in the Hugging Face repo.
	public let path: String
	public let size: Int64
	/// Lowercase hex SHA-256 of the file contents.
	public let sha256: String
}

/// A local LLM offered for AI Transforms. Files are fetched from `repo` at the pinned `revision` only.
public struct LocalModel: Equatable, Sendable, Identifiable {
	public let id: String
	public let displayName: String
	/// Hugging Face repo, e.g. `mlx-community/...`.
	public let repo: String
	/// Full commit hash the files are pinned to.
	public let revision: String
	public let files: [LocalModelFile]
	public let totalBytes: Int64
	/// 1-5, same scale as `models.json`.
	public let accuracyStars: Int
	/// 1-5, same scale as `models.json`.
	public let speedStars: Int
	/// End-of-turn tokens to stop on in addition to the tokenizer's own EOS token.
	public let extraEOSTokens: [String]
}

public enum LocalModelCatalog {
	/// The two curated models, in display order.
	public static let models: [LocalModel] = [
		LocalModel(
			id: "gemma4-e4b",
			displayName: "Gemma 4 E4B",
			repo: "mlx-community/gemma-4-e4b-it-4bit",
			revision: "475b9088d29754a3379866cf5aeb6b41acd313c2",
			files: [
				LocalModelFile(path: "chat_template.jinja", size: 17336, sha256: "2f1b4d75d067bae3fe44e676721c7f077d243bc007156cb9c2f8b5836613d082"),
				LocalModelFile(path: "config.json", size: 6628, sha256: "780ccb3a514a5f1ced161d383f948fc22eca9b84b752ca19494f625bd9bad7a6"),
				LocalModelFile(path: "generation_config.json", size: 208, sha256: "d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de"),
				LocalModelFile(path: "model.safetensors", size: 5146800534, sha256: "932b8271fc3fe65adcc78b96c10c6268bbfb13e8f67d1358727c0d6ee97e1eff"),
				LocalModelFile(path: "model.safetensors.index.json", size: 240961, sha256: "f8accac59ee7efe87e0c298c854610b262c3cadd477407503147c71209ff0093"),
				LocalModelFile(path: "processor_config.json", size: 1316, sha256: "de3e580aebdc98272d4c4547daffe6525fcbae18a83a0e0bcf0d7444d4ee6f37"),
				LocalModelFile(path: "tokenizer.json", size: 32169626, sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
				LocalModelFile(path: "tokenizer_config.json", size: 2740, sha256: "080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656")
			],
			totalBytes: 5179239349,
			accuracyStars: 3,
			speedStars: 5,
			extraEOSTokens: ["<turn|>"]
		),
		LocalModel(
			id: "mistral-small-3.2",
			displayName: "Mistral Small 3.2",
			repo: "mlx-community/Mistral-Small-3.2-24B-Instruct-2506-4bit",
			revision: "2a1d5eabfc504747bdc24178394821a1efc0edde",
			files: [
				LocalModelFile(path: "chat_template.jinja", size: 415, sha256: "d99c0a28fd4eebd7ba2cc0309651f6d7c5486024989bc42f6bb4cc558d553689"),
				LocalModelFile(path: "config.json", size: 1081, sha256: "0f9f2c41325bb88c630b49f754e7539a78a890e43709809b06f86b3726a962f2"),
				LocalModelFile(path: "generation_config.json", size: 135, sha256: "ac52ac4e326beae33b9dd33f5fca0301fc563e34becfe98ee210ee2b853d93bb"),
				LocalModelFile(path: "model-00001-of-00003.safetensors", size: 5285177419, sha256: "b14ef6edd1fab31b052054c71f7c3f41f387a43e02f1c3eb99a627f162f6bbb2"),
				LocalModelFile(path: "model-00002-of-00003.safetensors", size: 5314713098, sha256: "e61504f270c677da853c0b09e7a2d9745f8e964cc3bb12956732535d972db7b7"),
				LocalModelFile(path: "model-00003-of-00003.safetensors", size: 2660302214, sha256: "f01eb88b488cf2e2291b8e3ab116039ab13d35546c36c58196420fe9ed59c2be"),
				LocalModelFile(path: "model.safetensors.index.json", size: 93273, sha256: "8f585f22a31efe4c005dafc116b3905f3e52ed31c99598b23e8b242bfe736eca"),
				LocalModelFile(path: "special_tokens_map.json", size: 21311, sha256: "5bc5d1c106bf86895473568ef5211f3fde8415e6fdee039223d6db8ca52cbe01"),
				LocalModelFile(path: "tokenizer.json", size: 17078037, sha256: "b76085f9923309d873994d444989f7eb6ec074b06f25b58f1e8d7b7741070949"),
				LocalModelFile(path: "tokenizer_config.json", size: 198055, sha256: "70b26ab59c2c959a0dee2b0f6146a2e9d3c2b61b3995d6d584eb975f522b4c92")
			],
			totalBytes: 13277585038,
			accuracyStars: 5,
			speedStars: 3,
			extraEOSTokens: []
		)
	]

	public static func model(id: String) -> LocalModel? {
		models.first { $0.id == id }
	}
}
