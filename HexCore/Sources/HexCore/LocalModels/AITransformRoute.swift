import Foundation

/// The path the AI hotkey's transform takes, read from settings when the hotkey is pressed.
public enum AITransformRoute: Equatable, Sendable {
	/// The API configuration.
	case api
	/// The local catalog model with this ID. The caller still checks that it is downloaded.
	case local(modelID: String)
	/// Local is chosen but the stored ID is empty or not in the catalog, so there is nothing to run.
	case localModelMissing

	public init(runLocation: AIRunLocation, localModelID: String) {
		switch runLocation {
		case .api:
			self = .api
		case .local:
			if let model = LocalModelCatalog.model(id: localModelID) {
				self = .local(modelID: model.id)
			} else {
				self = .localModelMissing
			}
		}
	}
}
