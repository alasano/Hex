import Foundation

public enum RecordingAudioBehavior: String, Codable, CaseIterable, Equatable, Sendable {
	case pauseMedia
	case mute
	case doNothing
}

/// Which backend serves AI transform requests.
public enum AIProviderType: String, Codable, CaseIterable, Equatable, Sendable {
	case openai
	case openaiCompatible
}

/// Where AI transforms run: on this Mac with a downloaded model, or through a provider's API.
public enum AIRunLocation: String, Codable, CaseIterable, Equatable, Sendable {
	case local
	case api
}

/// User-configurable settings saved to disk.
public struct HexSettings: Codable, Equatable, Sendable {
	public static let defaultPasteLastTranscriptHotkey = HotKey(key: .v, modifiers: [.option, .shift])
	public static let baseSoundEffectsVolume: Double = HexCoreConstants.baseSoundEffectsVolume
	public static let defaultWordRemovals: [WordRemoval] = [
		.init(pattern: "uh+"),
		.init(pattern: "um+"),
		.init(pattern: "er+"),
		.init(pattern: "hm+")
	]

	public static var defaultPasteLastTranscriptHotkeyDescription: String {
		let modifiers = defaultPasteLastTranscriptHotkey.modifiers.sorted.map { $0.stringValue }.joined()
		let key = defaultPasteLastTranscriptHotkey.key?.toString ?? ""
		return modifiers + key
	}

	public var soundEffectsEnabled: Bool
	public var soundEffectsVolume: Double
	public var hotkey: HotKey
	public var openOnLogin: Bool
	public var showDockIcon: Bool
	public var selectedModel: String
	public var useClipboardPaste: Bool
	public var preventSystemSleep: Bool
	public var recordingAudioBehavior: RecordingAudioBehavior
	public var minimumKeyTime: Double
	public var copyToClipboard: Bool
	public var useDoubleTapOnly: Bool
	public var outputLanguage: String?
	public var selectedMicrophoneID: String?
	public var saveTranscriptionHistory: Bool
	public var maxHistoryEntries: Int?
	public var pasteLastTranscriptHotkey: HotKey?
	public var hasCompletedModelBootstrap: Bool
	public var hasCompletedStorageMigration: Bool
	public var wordRemovalsEnabled: Bool
	public var wordRemovals: [WordRemoval]
	public var wordRemappings: [WordRemapping]
	public var convertNumberWordsToDigits: Bool
	public var convertSpokenYearsToDigits: Bool

	// AI Transforms
	public var aiTransformEnabled: Bool
	public var aiTransformHotkey: HotKey?
	public var aiTransformPrompt: String
	public var aiRunLocation: AIRunLocation
	/// Catalog ID (`LocalModelCatalog`) of the chosen local model. Empty means none chosen.
	public var aiLocalModelID: String
	public var aiProviderType: AIProviderType
	public var aiModelName: String
	public var aiCompatibleBaseURL: String
	public var aiCompatibleModelName: String
	/// Reasoning effort sent to OpenAI. Empty means omit it and use the model's default.
	public var aiReasoningEffort: String
	/// Reasoning effort sent to the OpenAI-compatible provider. Empty means omit it and use the model's default.
	public var aiCompatibleReasoningEffort: String
	/// Service tier sent to OpenAI (e.g. "ultrafast"). Empty means omit it and use the account default.
	public var aiServiceTier: String
	/// Service tier sent to the OpenAI-compatible provider. Empty means omit it.
	public var aiCompatibleServiceTier: String
	public var aiMaxOutputTokens: Int

	/// Model to use for the currently selected AI provider. Switching to a preset
	/// that does not accept the current reasoning effort resets it to the model default.
	public var activeAIModelName: String {
		get {
			switch aiProviderType {
			case .openai: return aiModelName
			case .openaiCompatible: return aiCompatibleModelName
			}
		}
		set {
			switch aiProviderType {
			case .openai: aiModelName = newValue
			case .openaiCompatible: aiCompatibleModelName = newValue
			}
			if let preset = aiProviderType.modelPreset(id: newValue),
			   !activeAIReasoningEffort.isEmpty,
			   !preset.reasoningEfforts.contains(activeAIReasoningEffort)
			{
				activeAIReasoningEffort = ""
			}
		}
	}

	/// Reasoning effort for the currently selected AI provider.
	public var activeAIReasoningEffort: String {
		get {
			switch aiProviderType {
			case .openai: return aiReasoningEffort
			case .openaiCompatible: return aiCompatibleReasoningEffort
			}
		}
		set {
			switch aiProviderType {
			case .openai: aiReasoningEffort = newValue
			case .openaiCompatible: aiCompatibleReasoningEffort = newValue
			}
		}
	}

	/// Service tier for the currently selected AI provider.
	public var activeAIServiceTier: String {
		get {
			switch aiProviderType {
			case .openai: return aiServiceTier
			case .openaiCompatible: return aiCompatibleServiceTier
			}
		}
		set {
			switch aiProviderType {
			case .openai: aiServiceTier = newValue
			case .openaiCompatible: aiCompatibleServiceTier = newValue
			}
		}
	}

	public init(
		soundEffectsEnabled: Bool = true,
		soundEffectsVolume: Double = HexSettings.baseSoundEffectsVolume,
		hotkey: HotKey = .init(key: nil, modifiers: [.option]),
		openOnLogin: Bool = false,
		showDockIcon: Bool = true,
		selectedModel: String = ParakeetModel.multilingualV3.identifier,
		useClipboardPaste: Bool = true,
		preventSystemSleep: Bool = true,
		recordingAudioBehavior: RecordingAudioBehavior = .doNothing,
		minimumKeyTime: Double = HexCoreConstants.defaultMinimumKeyTime,
		copyToClipboard: Bool = false,
		useDoubleTapOnly: Bool = false,
		outputLanguage: String? = nil,
		selectedMicrophoneID: String? = nil,
		saveTranscriptionHistory: Bool = true,
		maxHistoryEntries: Int? = nil,
		pasteLastTranscriptHotkey: HotKey? = HexSettings.defaultPasteLastTranscriptHotkey,
		hasCompletedModelBootstrap: Bool = false,
		hasCompletedStorageMigration: Bool = false,
		wordRemovalsEnabled: Bool = false,
		wordRemovals: [WordRemoval] = HexSettings.defaultWordRemovals,
		wordRemappings: [WordRemapping] = [],
		convertNumberWordsToDigits: Bool = false,
		convertSpokenYearsToDigits: Bool = false,
		aiTransformEnabled: Bool = false,
		aiTransformHotkey: HotKey? = nil,
		aiTransformPrompt: String = "",
		aiRunLocation: AIRunLocation = .api,
		aiLocalModelID: String = "",
		aiProviderType: AIProviderType = .openai,
		aiModelName: String = "gpt-6-luna",
		aiCompatibleBaseURL: String = "",
		aiCompatibleModelName: String = "gpt-oss-120b",
		aiReasoningEffort: String = "low",
		aiCompatibleReasoningEffort: String = "",
		aiServiceTier: String = "",
		aiCompatibleServiceTier: String = "",
		aiMaxOutputTokens: Int = 32768
	) {
		self.soundEffectsEnabled = soundEffectsEnabled
		self.soundEffectsVolume = soundEffectsVolume
		self.hotkey = hotkey
		self.openOnLogin = openOnLogin
		self.showDockIcon = showDockIcon
		self.selectedModel = selectedModel
		self.useClipboardPaste = useClipboardPaste
		self.preventSystemSleep = preventSystemSleep
		self.recordingAudioBehavior = recordingAudioBehavior
		self.minimumKeyTime = minimumKeyTime
		self.copyToClipboard = copyToClipboard
		self.useDoubleTapOnly = useDoubleTapOnly
		self.outputLanguage = outputLanguage
		self.selectedMicrophoneID = selectedMicrophoneID
		self.saveTranscriptionHistory = saveTranscriptionHistory
		self.maxHistoryEntries = maxHistoryEntries
		self.pasteLastTranscriptHotkey = pasteLastTranscriptHotkey
		self.hasCompletedModelBootstrap = hasCompletedModelBootstrap
		self.hasCompletedStorageMigration = hasCompletedStorageMigration
		self.wordRemovalsEnabled = wordRemovalsEnabled
		self.wordRemovals = wordRemovals
		self.wordRemappings = wordRemappings
		self.convertNumberWordsToDigits = convertNumberWordsToDigits
		self.convertSpokenYearsToDigits = convertSpokenYearsToDigits
		self.aiTransformEnabled = aiTransformEnabled
		self.aiTransformHotkey = aiTransformHotkey
		self.aiTransformPrompt = aiTransformPrompt
		self.aiRunLocation = aiRunLocation
		self.aiLocalModelID = aiLocalModelID
		self.aiProviderType = aiProviderType
		self.aiModelName = aiModelName
		self.aiCompatibleBaseURL = aiCompatibleBaseURL
		self.aiCompatibleModelName = aiCompatibleModelName
		self.aiReasoningEffort = aiReasoningEffort
		self.aiCompatibleReasoningEffort = aiCompatibleReasoningEffort
		self.aiServiceTier = aiServiceTier
		self.aiCompatibleServiceTier = aiCompatibleServiceTier
		self.aiMaxOutputTokens = aiMaxOutputTokens
	}

	public init(from decoder: Decoder) throws {
		self.init()
		let container = try decoder.container(keyedBy: HexSettingKey.self)
		for field in HexSettingsSchema.fields {
			try field.decode(into: &self, from: container)
		}
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: HexSettingKey.self)
		for field in HexSettingsSchema.fields {
			try field.encode(self, into: &container)
		}
	}
}

// MARK: - Schema

private enum HexSettingKey: String, CodingKey, CaseIterable {
	case soundEffectsEnabled
	case soundEffectsVolume
	case hotkey
	case openOnLogin
	case showDockIcon
	case selectedModel
	case useClipboardPaste
	case preventSystemSleep
	case recordingAudioBehavior
	case pauseMediaOnRecord // Legacy
	case minimumKeyTime
	case copyToClipboard
	case useDoubleTapOnly
	case outputLanguage
	case selectedMicrophoneID
	case saveTranscriptionHistory
	case maxHistoryEntries
	case pasteLastTranscriptHotkey
	case hasCompletedModelBootstrap
	case hasCompletedStorageMigration
	case wordRemovalsEnabled
	case wordRemovals
	case wordRemappings
	case convertNumberWordsToDigits
	case convertSpokenYearsToDigits
	case aiTransformEnabled
	case aiTransformHotkey
	case aiTransformPrompt
	case aiRunLocation
	case aiLocalModelID
	case aiProviderType
	case aiModelName
	case aiCompatibleBaseURL
	case aiCompatibleModelName
	case aiReasoningEffort
	case aiCompatibleReasoningEffort
	case aiServiceTier
	case aiCompatibleServiceTier
	case aiMaxOutputTokens
}

private struct SettingsField<Value: Codable & Sendable> {
	let key: HexSettingKey
	let keyPath: WritableKeyPath<HexSettings, Value>
	let defaultValue: Value
	let decodeStrategy: (KeyedDecodingContainer<HexSettingKey>, HexSettingKey, Value) throws -> Value
	let encodeStrategy: (inout KeyedEncodingContainer<HexSettingKey>, HexSettingKey, Value) throws -> Void

	init(
		_ key: HexSettingKey,
		keyPath: WritableKeyPath<HexSettings, Value>,
		default defaultValue: Value,
		decode: ((KeyedDecodingContainer<HexSettingKey>, HexSettingKey, Value) throws -> Value)? = nil,
		encode: ((inout KeyedEncodingContainer<HexSettingKey>, HexSettingKey, Value) throws -> Void)? = nil
	) {
		self.key = key
		self.keyPath = keyPath
		self.defaultValue = defaultValue
		self.decodeStrategy = decode ?? { container, key, defaultValue in
			try container.decodeIfPresent(Value.self, forKey: key) ?? defaultValue
		}
		self.encodeStrategy = encode ?? { container, key, value in
			try container.encode(value, forKey: key)
		}
	}

	func eraseToAny() -> AnySettingsField {
		AnySettingsField(
			key: key,
			decode: { container, settings in
				let value = try decodeStrategy(container, key, defaultValue)
				settings[keyPath: keyPath] = value
			},
			encode: { settings, container in
				let value = settings[keyPath: keyPath]
				try encodeStrategy(&container, key, value)
			}
		)
	}
}

private struct AnySettingsField {
	let key: HexSettingKey
	let decode: (KeyedDecodingContainer<HexSettingKey>, inout HexSettings) throws -> Void
	let encode: (HexSettings, inout KeyedEncodingContainer<HexSettingKey>) throws -> Void

	func decode(into settings: inout HexSettings, from container: KeyedDecodingContainer<HexSettingKey>) throws {
		try decode(container, &settings)
	}

	func encode(_ settings: HexSettings, into container: inout KeyedEncodingContainer<HexSettingKey>) throws {
		try encode(settings, &container)
	}
}

private enum HexSettingsSchema {
	static let defaults = HexSettings()

	nonisolated(unsafe) static let fields: [AnySettingsField] = [
		SettingsField(.soundEffectsEnabled, keyPath: \.soundEffectsEnabled, default: defaults.soundEffectsEnabled).eraseToAny(),
		SettingsField(.soundEffectsVolume, keyPath: \.soundEffectsVolume, default: defaults.soundEffectsVolume).eraseToAny(),
		SettingsField(.hotkey, keyPath: \.hotkey, default: defaults.hotkey).eraseToAny(),
		SettingsField(.openOnLogin, keyPath: \.openOnLogin, default: defaults.openOnLogin).eraseToAny(),
		SettingsField(.showDockIcon, keyPath: \.showDockIcon, default: defaults.showDockIcon).eraseToAny(),
		SettingsField(.selectedModel, keyPath: \.selectedModel, default: defaults.selectedModel).eraseToAny(),
		SettingsField(.useClipboardPaste, keyPath: \.useClipboardPaste, default: defaults.useClipboardPaste).eraseToAny(),
		SettingsField(.preventSystemSleep, keyPath: \.preventSystemSleep, default: defaults.preventSystemSleep).eraseToAny(),
		SettingsField(
			.recordingAudioBehavior,
			keyPath: \.recordingAudioBehavior,
			default: defaults.recordingAudioBehavior,
			decode: { container, key, defaultValue in
				if let value = try container.decodeIfPresent(RecordingAudioBehavior.self, forKey: key) {
					return value
				}
				if let legacyPause = try container.decodeIfPresent(Bool.self, forKey: .pauseMediaOnRecord) {
					return legacyPause ? .pauseMedia : .doNothing
				}
				return defaultValue
			}
		).eraseToAny(),
		SettingsField(.minimumKeyTime, keyPath: \.minimumKeyTime, default: defaults.minimumKeyTime).eraseToAny(),
		SettingsField(.copyToClipboard, keyPath: \.copyToClipboard, default: defaults.copyToClipboard).eraseToAny(),
		SettingsField(.useDoubleTapOnly, keyPath: \.useDoubleTapOnly, default: defaults.useDoubleTapOnly).eraseToAny(),
		SettingsField(
			.outputLanguage,
			keyPath: \.outputLanguage,
			default: defaults.outputLanguage,
			encode: { container, key, value in
				try container.encodeIfPresent(value, forKey: key)
			}
		).eraseToAny(),
		SettingsField(
			.selectedMicrophoneID,
			keyPath: \.selectedMicrophoneID,
			default: defaults.selectedMicrophoneID,
			encode: { container, key, value in
				try container.encodeIfPresent(value, forKey: key)
			}
		).eraseToAny(),
		SettingsField(.saveTranscriptionHistory, keyPath: \.saveTranscriptionHistory, default: defaults.saveTranscriptionHistory).eraseToAny(),
		SettingsField(
			.maxHistoryEntries,
			keyPath: \.maxHistoryEntries,
			default: defaults.maxHistoryEntries,
			encode: { container, key, value in
				try container.encodeIfPresent(value, forKey: key)
			}
		).eraseToAny(),
		SettingsField(
			.pasteLastTranscriptHotkey,
			keyPath: \.pasteLastTranscriptHotkey,
			default: defaults.pasteLastTranscriptHotkey,
			encode: { container, key, value in
				try container.encodeIfPresent(value, forKey: key)
			}
		).eraseToAny(),
		SettingsField(.hasCompletedModelBootstrap, keyPath: \.hasCompletedModelBootstrap, default: defaults.hasCompletedModelBootstrap).eraseToAny(),
		SettingsField(.hasCompletedStorageMigration, keyPath: \.hasCompletedStorageMigration, default: defaults.hasCompletedStorageMigration).eraseToAny(),
		SettingsField(.wordRemovalsEnabled, keyPath: \.wordRemovalsEnabled, default: defaults.wordRemovalsEnabled).eraseToAny(),
		SettingsField(
			.wordRemovals,
			keyPath: \.wordRemovals,
			default: defaults.wordRemovals
		).eraseToAny(),
		SettingsField(
			.wordRemappings,
			keyPath: \.wordRemappings,
			default: defaults.wordRemappings
		).eraseToAny(),
		SettingsField(.convertNumberWordsToDigits, keyPath: \.convertNumberWordsToDigits, default: defaults.convertNumberWordsToDigits).eraseToAny(),
		SettingsField(.convertSpokenYearsToDigits, keyPath: \.convertSpokenYearsToDigits, default: defaults.convertSpokenYearsToDigits).eraseToAny(),
		SettingsField(.aiTransformEnabled, keyPath: \.aiTransformEnabled, default: defaults.aiTransformEnabled).eraseToAny(),
		SettingsField(
			.aiTransformHotkey,
			keyPath: \.aiTransformHotkey,
			default: defaults.aiTransformHotkey,
			encode: { container, key, value in
				try container.encodeIfPresent(value, forKey: key)
			}
		).eraseToAny(),
		SettingsField(.aiTransformPrompt, keyPath: \.aiTransformPrompt, default: defaults.aiTransformPrompt).eraseToAny(),
		SettingsField(.aiRunLocation, keyPath: \.aiRunLocation, default: defaults.aiRunLocation).eraseToAny(),
		SettingsField(.aiLocalModelID, keyPath: \.aiLocalModelID, default: defaults.aiLocalModelID).eraseToAny(),
		SettingsField(.aiProviderType, keyPath: \.aiProviderType, default: defaults.aiProviderType).eraseToAny(),
		SettingsField(.aiModelName, keyPath: \.aiModelName, default: defaults.aiModelName).eraseToAny(),
		SettingsField(.aiCompatibleBaseURL, keyPath: \.aiCompatibleBaseURL, default: defaults.aiCompatibleBaseURL).eraseToAny(),
		SettingsField(.aiCompatibleModelName, keyPath: \.aiCompatibleModelName, default: defaults.aiCompatibleModelName).eraseToAny(),
		SettingsField(.aiReasoningEffort, keyPath: \.aiReasoningEffort, default: defaults.aiReasoningEffort).eraseToAny(),
		SettingsField(.aiCompatibleReasoningEffort, keyPath: \.aiCompatibleReasoningEffort, default: defaults.aiCompatibleReasoningEffort).eraseToAny(),
		SettingsField(.aiServiceTier, keyPath: \.aiServiceTier, default: defaults.aiServiceTier).eraseToAny(),
		SettingsField(.aiCompatibleServiceTier, keyPath: \.aiCompatibleServiceTier, default: defaults.aiCompatibleServiceTier).eraseToAny(),
		SettingsField(.aiMaxOutputTokens, keyPath: \.aiMaxOutputTokens, default: defaults.aiMaxOutputTokens).eraseToAny()
	]
}
