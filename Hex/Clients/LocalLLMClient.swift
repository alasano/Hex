//
//  LocalLLMClient.swift
//  Hex
//
//  Runs AI transforms on a downloaded catalog model with MLX.
//  This file must not import WhisperKit: some of its public names overlap with MLX's.
//

import Dependencies
import DependenciesMacros
import Foundation
import HexCore
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

private let logger = HexLog.ai

/// Downloads, loads and runs the local models in `LocalModelCatalog`.
@DependencyClient
struct LocalLLMClient: Sendable {
	/// Every catalog file of the model is on disk at its catalog size. Unknown IDs are not downloaded.
	var isDownloaded: @Sendable (_ modelID: String) async -> Bool = { _ in false }

	/// Downloads the model's catalog files at the pinned commit and verifies their SHA-256.
	/// Cancel the calling task to stop; nothing is left behind after a cancel or a failure.
	/// Returns at once if the model is already downloaded.
	var download: @Sendable (_ modelID: String, _ progress: @escaping @Sendable (Progress) -> Void) async throws -> Void

	/// Unloads the model if it is in memory and deletes its folder.
	var delete: @Sendable (_ modelID: String) async throws -> Void

	/// Rewrites `text` with the user's prompt on the local model, loading it first if needed.
	/// Throws if the model isn't downloaded, fails to load, times out, or returns no text.
	var transform: @Sendable (_ text: String, _ customPrompt: String, _ modelID: String) async throws -> String

	/// Loads the model and runs a one-token generation, so the next transform starts warm.
	var preload: @Sendable (_ modelID: String) async throws -> Void
}

extension LocalLLMClient: DependencyKey {
	/// One instance for the app, so the one-model rule and the download bookkeeping hold however
	/// often the dependency is read.
	private static let sharedLive = LocalLLMClientLive()
	static let liveValue: Self = .live(sharedLive)

	static func live(_ live: LocalLLMClientLive) -> Self {
		Self(
			isDownloaded: { live.isDownloaded($0) },
			download: { try await live.download($0, progress: $1) },
			delete: { try await live.delete($0) },
			transform: { try await live.transform($0, customPrompt: $1, modelID: $2) },
			preload: { try await live.preload($0) }
		)
	}
}

extension DependencyValues {
	var localLLM: LocalLLMClient {
		get { self[LocalLLMClient.self] }
		set { self[LocalLLMClient.self] = newValue }
	}
}

// MARK: - Errors

enum LocalLLMError: Error, LocalizedError {
	case unknownModel(String)
	case notDownloaded(String)

	var errorDescription: String? {
		switch self {
		case let .unknownModel(id): return "Unknown local model: \(id)"
		case let .notDownloaded(id): return "The local model \(id) isn't downloaded"
		}
	}
}

// MARK: - Live implementation

final class LocalLLMClientLive: Sendable {
	/// `Application Support/com.alasano.Hex`.
	let base: URL

	/// Where downloaded models are kept, `Application Support/com.alasano.Hex`.
	static var defaultBase: URL {
		FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("com.alasano.Hex", isDirectory: true)
	}
	private let downloader: LocalModelDownloader
	private let host: LocalModelHost<ModelContainer>
	private let downloads = ActiveDownloads()

	init(
		idleDelay: Duration = LocalTransform.idleUnloadDelay,
		downloader: LocalModelDownloader = LocalModelDownloader()
	) {
		let base = Self.defaultBase
		self.base = base
		self.downloader = downloader
		self.host = LocalModelHost<ModelContainer>(
			idleDelay: idleDelay,
			load: { model in try await Self.load(model, base: base) },
			didUnload: { modelID in
				// The host no longer holds the container; return MLX's cached buffers to the system.
				Memory.clearCache()
				logger.notice("Local model unloaded: \(modelID, privacy: .public), MLX active memory now \(Memory.activeMemory) bytes")
			}
		)
	}

	// MARK: Files

	func isDownloaded(_ modelID: String) -> Bool {
		guard let model = LocalModelCatalog.model(id: modelID) else { return false }
		return LocalModelStorage.isDownloaded(model, in: LocalModelStorage.modelFolder(for: model, in: base))
	}

	func download(_ modelID: String, progress: @escaping @Sendable (Progress) -> Void) async throws {
		let model = try catalogModel(modelID)
		if isDownloaded(modelID) {
			logger.notice("Local model already downloaded: \(modelID, privacy: .public)")
			let done = Progress(totalUnitCount: model.totalBytes)
			done.completedUnitCount = model.totalBytes
			progress(done)
			return
		}
		let temporaryFolder = LocalModelStorage.newTemporaryFolder(in: base)
		await downloads.begin(temporaryFolder, removingStaleIn: LocalModelStorage.temporaryRoot(in: base))
		do {
			try await downloader.download(model, base: base, temporaryFolder: temporaryFolder, progress: progress)
		} catch {
			await downloads.end(temporaryFolder)
			throw error
		}
		await downloads.end(temporaryFolder)
	}

	func delete(_ modelID: String) async throws {
		let model = try catalogModel(modelID)
		let folder = LocalModelStorage.modelFolder(for: model, in: base)
		// Under the host's control: no load of this model can start until the folder is gone, so
		// one that arrives meanwhile fails cleanly with `notDownloaded` instead of reading files
		// as they are removed.
		try await host.unload(modelID: modelID) {
			if FileManager.default.fileExists(atPath: folder.path) {
				try FileManager.default.removeItem(at: folder)
			}
		}
		logger.notice("Local model deleted: \(modelID, privacy: .public)")
	}

	// MARK: Generation

	func transform(_ text: String, customPrompt: String, modelID: String) async throws -> String {
		let model = try catalogModel(modelID)
		let instructions = AITransformPrompt.instructions(customPrompt: customPrompt)
		let userInput = AITransformPrompt.userInput(text: text)
		return try await host.withModel(model) { container in
			let raw = try await LocalTransform.withTimeout(LocalTransform.generationTimeout) {
				try await Self.generate(
					on: container, modelID: modelID,
					chat: [.system(instructions), .user(userInput)],
					maxTokens: LocalTransform.maxOutputTokens, label: "transform")
			}
			let result = try LocalTransform.finalOutput(raw)
			logger.info("Local transform result: \(result, privacy: .private)")
			return result
		}
	}

	func preload(_ modelID: String) async throws {
		let model = try catalogModel(modelID)
		try await host.withModel(model) { container in
			// The first generation after a load pays one-time setup (about 10x slower in phase 0).
			// One token with the same chat shape as a transform moves that cost here.
			_ = try await LocalTransform.withTimeout(LocalTransform.generationTimeout) {
				try await Self.generate(
					on: container, modelID: modelID,
					chat: [.system("Reply with one word."), .user("Ready?")],
					maxTokens: 1, label: "warm-up")
			}
		}
	}

	// MARK: Private

	private func catalogModel(_ modelID: String) throws -> LocalModel {
		guard let model = LocalModelCatalog.model(id: modelID) else { throw LocalLLMError.unknownModel(modelID) }
		return model
	}

	/// Loads from the model's own folder. The downloader refuses every call, so a load can never
	/// reach the network, even if MLX decided it was missing a file.
	private static func load(_ model: LocalModel, base: URL) async throws -> ModelContainer {
		let folder = LocalModelStorage.modelFolder(for: model, in: base)
		guard LocalModelStorage.isDownloaded(model, in: folder) else { throw LocalLLMError.notDownloaded(model.id) }
		var configuration = ModelConfiguration(directory: folder)
		configuration.extraEOSTokens = Set(model.extraEOSTokens)
		let start = Date()
		let container = try await LLMModelFactory.shared.loadContainer(
			from: NoNetworkDownloader(),
			using: #huggingFaceTokenizerLoader(),
			configuration: configuration
		)
		logger.notice("Local model loaded: \(model.id, privacy: .public) in \(String(format: "%.2f", Date().timeIntervalSince(start)), privacy: .public) s, MLX active memory \(Memory.activeMemory) bytes")
		return container
	}

	/// Generates with the model's `generation_config.json` sampling and returns the answer text.
	/// Reasoning events are dropped; Gemma's thinking is off because nothing enables it.
	///
	/// Returns only after MLX's generation task has finished, on success and on cancel or timeout
	/// alike. Ending the stream only asks that task to stop; it keeps using the model through its
	/// current decode step. Waiting here means the host's use of the model, and so any unload,
	/// `Memory.clearCache()` or next load, comes after MLX is done with it.
	private static func generate(
		on container: ModelContainer,
		modelID: String,
		chat: [Chat.Message],
		maxTokens: Int,
		label: String
	) async throws -> String {
		var configured = container.defaultGenerateParameters
		configured.maxTokens = maxTokens
		let parameters = configured
		let start = Date()
		let output = try await container.perform(nonSendable: UserInput(chat: chat)) { context, userInput in
			let input = try await context.processor.prepare(input: userInput)
			let iterator = try TokenIterator(input: input, model: context.model, parameters: parameters)
			let (stream, generation) = generateTask(
				promptTokenCount: input.text.tokens.size,
				modelConfiguration: context.configuration,
				tokenizer: context.tokenizer,
				iterator: iterator,
				toolCallPolicy: parameters.toolCallPolicy
			)
			// From here nothing throws before `generation` has been awaited.
			var text = ""
			var info: GenerateCompletionInfo?
			await withTaskCancellationHandler {
				for await event in stream {
					switch event {
					case let .chunk(chunk): text += chunk
					case let .info(completion): info = completion
					default: break
					}
				}
			} onCancel: {
				generation.cancel()
			}
			await generation.value
			logger.notice("Local \(label, privacy: .public) on \(modelID, privacy: .public): generation task finished (cancelled: \(Task.isCancelled, privacy: .public)), MLX active memory \(Memory.activeMemory) bytes")
			return GenerationOutput(text: text, info: info)
		}
		try Task.checkCancellation()
		let seconds = Date().timeIntervalSince(start)
		let info = output.info
		logger.notice("Local \(label, privacy: .public) on \(modelID, privacy: .public): \(String(format: "%.2f", seconds), privacy: .public) s, \(info?.promptTokenCount ?? -1) prompt tokens, \(info?.generationTokenCount ?? -1) output tokens, stop \(info.map { String(describing: $0.stopReason) } ?? "unknown", privacy: .public)")
		return output.text
	}
}

private struct GenerationOutput: Sendable {
	let text: String
	let info: GenerateCompletionInfo?
}

/// Temporary folders of downloads running in this process. Any other folder in `llm-tmp/` was
/// left by a download that never finished (a crash or force quit) and is removed.
private actor ActiveDownloads {
	private var folders: Set<URL> = []

	func begin(_ folder: URL, removingStaleIn root: URL) {
		let fm = FileManager.default
		let existing = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
		for stale in LocalModelStorage.staleTemporaryFolders(existing, active: Array(folders)) {
			try? fm.removeItem(at: stale)
			logger.notice("Removed stale local model download folder \(stale.lastPathComponent, privacy: .public)")
		}
		folders.insert(folder)
	}

	func end(_ folder: URL) {
		folders.remove(folder)
	}
}

/// Loading must not touch the network: any download request fails the load.
private struct NoNetworkDownloader: MLXLMCommon.Downloader {
	func download(
		id: String, revision: String?, matching patterns: [String], useLatest: Bool,
		progressHandler: @Sendable @escaping (Progress) -> Void
	) async throws -> URL {
		throw LocalLLMError.notDownloaded(id)
	}
}
