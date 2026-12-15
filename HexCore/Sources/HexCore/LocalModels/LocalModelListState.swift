import Foundation

/// Download bookkeeping for the local model list in AI Transforms: which catalog models are on
/// disk, and the one download in flight. The app's reducer owns the effects; this type owns the
/// rules, so they can be tested without MLX or the app target.
public struct LocalModelListState: Equatable, Sendable {
	public struct ActiveDownload: Equatable, Sendable {
		public let id: UUID
		public let modelID: String
		/// 0...1.
		public var progress: Double
	}

	/// Catalog IDs whose files are all on disk.
	public private(set) var downloadedModelIDs: Set<String> = []
	public private(set) var activeDownload: ActiveDownload?
	/// One line shown under the list. Cleared when a download starts.
	public var error: String?

	public init() {}

	public func isDownloaded(_ modelID: String) -> Bool {
		downloadedModelIDs.contains(modelID)
	}

	public func isDownloading(_ modelID: String) -> Bool {
		activeDownload?.modelID == modelID
	}

	/// A download starts only for a catalog model that isn't on disk and isn't already downloading.
	public func canStartDownload(_ modelID: String) -> Bool {
		LocalModelCatalog.model(id: modelID) != nil && !isDownloaded(modelID) && !isDownloading(modelID)
	}

	/// Whether the download icon also selects its model. It does only when the current
	/// selection can't run (empty, unknown or not downloaded), so downloading a second model
	/// never moves AI Transforms off one that works.
	public func downloadSelectsModel(currentSelection: String) -> Bool {
		!AITransformReadiness.isReady(
			runLocation: .local,
			localModelID: currentSelection,
			downloadedLocalModels: downloadedModelIDs,
			hasAPIKey: false
		)
	}

	/// Records the status read from disk for every catalog model.
	public mutating func setDownloaded(_ modelIDs: Set<String>) {
		downloadedModelIDs = modelIDs
	}

	/// Starts tracking a download and returns the ID of the one it replaces, which the caller cancels.
	/// One download at a time.
	@discardableResult
	public mutating func begin(modelID: String, id: UUID) -> UUID? {
		let replaced = activeDownload?.id
		activeDownload = ActiveDownload(id: id, modelID: modelID, progress: 0)
		error = nil
		return replaced
	}

	/// Progress from a download that is no longer the active one is dropped.
	public mutating func updateProgress(_ fraction: Double, for id: UUID) {
		guard activeDownload?.id == id else { return }
		activeDownload?.progress = min(max(fraction, 0), 1)
	}

	/// The active download finished and verified. A stale completion is dropped.
	public mutating func complete(_ id: UUID) {
		guard let active = activeDownload, active.id == id else { return }
		downloadedModelIDs.insert(active.modelID)
		activeDownload = nil
	}

	/// The active download failed. `message` nil means it was cancelled and nothing is shown.
	/// A stale failure, such as the one a replaced download reports, is dropped.
	public mutating func fail(_ id: UUID, message: String?) {
		guard activeDownload?.id == id else { return }
		activeDownload = nil
		error = message
	}

	/// Stops tracking the active download and returns its ID, which the caller cancels.
	public mutating func cancel() -> UUID? {
		defer { activeDownload = nil }
		return activeDownload?.id
	}

	public mutating func markDeleted(_ modelID: String) {
		downloadedModelIDs.remove(modelID)
	}
}

/// Whether AI Transforms can run with the current settings.
public enum AITransformReadiness {
	/// API: an API key is saved for the selected provider.
	/// Local: the selected model is in the catalog and downloaded. An unknown or stale ID counts as none selected.
	public static func isReady(
		runLocation: AIRunLocation,
		localModelID: String,
		downloadedLocalModels: Set<String>,
		hasAPIKey: Bool
	) -> Bool {
		switch runLocation {
		case .api:
			return hasAPIKey
		case .local:
			return LocalModelCatalog.model(id: localModelID) != nil && downloadedLocalModels.contains(localModelID)
		}
	}
}
