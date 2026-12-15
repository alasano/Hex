//
//  LocalModelsFeature.swift
//  Hex
//
//  The Local model list in AI Transforms: selection, download, cancel and delete.
//  The download rules live in HexCore's `LocalModelListState`.
//

import AppKit
import ComposableArchitecture
import HexCore

private let logger = HexLog.ai

@Reducer
struct LocalModelsFeature {
	@ObservableState
	struct State: Equatable {
		@Shared(.hexSettings) var hexSettings: HexSettings
		var list = LocalModelListState()
		/// Briefly highlights the list, like `shouldFlashModelSection` for the Transcription Model list.
		var shouldFlashLocalModels = false

		var selectedModelID: String { hexSettings.aiLocalModelID }

		/// The selected model is in the catalog and on disk.
		var isSelectedModelReady: Bool {
			AITransformReadiness.isReady(
				runLocation: .local,
				localModelID: hexSettings.aiLocalModelID,
				downloadedLocalModels: list.downloadedModelIDs,
				hasAPIKey: false
			)
		}
	}

	enum Action: BindableAction {
		case binding(BindingAction<State>)
		/// Reads which catalog models are on disk.
		case refresh
		case downloadStatusLoaded(Set<String>)
		case selectModel(String)
		case downloadModel(String)
		case downloadProgress(id: UUID, fraction: Double)
		case downloadFinished(id: UUID, Result<Void, Error>)
		case cancelDownload
		case deleteModel(String)
		case deleteFinished(modelID: String, Result<Void, Error>)
		case showInFinder(String)
	}

	@Dependency(\.localLLM) var localLLM
	@Dependency(\.uuid) var uuid

	var body: some ReducerOf<Self> {
		BindingReducer()
		Reduce { state, action in
			switch action {
			case .binding:
				return .none

			case .refresh:
				return .run { send in
					var downloaded: Set<String> = []
					for model in LocalModelCatalog.models where await localLLM.isDownloaded(model.id) {
						downloaded.insert(model.id)
					}
					await send(.downloadStatusLoaded(downloaded))
				}

			case let .downloadStatusLoaded(downloaded):
				state.list.setDownloaded(downloaded)
				return .none

			case let .selectModel(modelID):
				guard LocalModelCatalog.model(id: modelID) != nil else { return .none }
				state.$hexSettings.withLock { $0.aiLocalModelID = modelID }
				return .none

			case let .downloadModel(modelID):
				guard state.list.canStartDownload(modelID) else { return .none }
				let id = uuid()
				let replaced = state.list.begin(modelID: modelID, id: id)
				logger.notice("Local model download requested: \(modelID, privacy: .public)")
				let download = Effect<Action>.run { send in
					do {
						try await localLLM.download(modelID) { progress in
							Task { await send(.downloadProgress(id: id, fraction: progress.fractionCompleted)) }
						}
						await send(.downloadFinished(id: id, .success(())))
					} catch {
						await send(.downloadFinished(id: id, .failure(error)))
					}
				}
				.cancellable(id: id)
				// One download at a time: cancelling the task makes the client remove its temporary files.
				if let replaced {
					return .merge(.cancel(id: replaced), download)
				}
				return download

			case let .downloadProgress(id, fraction):
				state.list.updateProgress(fraction, for: id)
				return .none

			case let .downloadFinished(id, .success):
				state.list.complete(id)
				return .none

			case let .downloadFinished(id, .failure(error)):
				state.list.fail(id, message: error is CancellationError ? nil : error.localizedDescription)
				return .none

			case .cancelDownload:
				guard let id = state.list.cancel() else { return .none }
				return .cancel(id: id)

			case let .deleteModel(modelID):
				guard state.list.isDownloaded(modelID) else { return .none }
				return .run { send in
					do {
						try await localLLM.delete(modelID)
						await send(.deleteFinished(modelID: modelID, .success(())))
					} catch {
						await send(.deleteFinished(modelID: modelID, .failure(error)))
					}
				}

			case let .deleteFinished(modelID, .success):
				state.list.markDeleted(modelID)
				state.list.error = nil
				return .none

			case let .deleteFinished(_, .failure(error)):
				state.list.error = error.localizedDescription
				return .send(.refresh)

			case let .showInFinder(modelID):
				guard let model = LocalModelCatalog.model(id: modelID) else { return .none }
				let folder = LocalModelStorage.modelFolder(for: model, in: LocalLLMClientLive.defaultBase)
				return .run { _ in
					await MainActor.run {
						NSWorkspace.shared.activateFileViewerSelecting([folder])
					}
				}
			}
		}
	}
}
