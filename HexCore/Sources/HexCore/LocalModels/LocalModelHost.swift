import Foundation

/// Keeps at most one local model in memory and decides when to load and release it.
///
/// - One model at a time: asking for a different model releases the current one before loading.
/// - Single-flight: callers that ask for a model while it is loading wait for that load.
/// - Idle release: `idleDelay` after the last use finishes, the model is released. The timer
///   only runs while nothing is using the model; a new use cancels it.
///
/// `Model` is whatever the app loads (an MLX `ModelContainer`); this type never looks inside it,
/// so the rules can be tested without MLX.
public actor LocalModelHost<Model: Sendable> {
	public typealias Load = @Sendable (LocalModel) async throws -> Model
	/// Called after the host has dropped its reference to the model with this ID.
	public typealias DidUnload = @Sendable (_ modelID: String) async -> Void

	private enum State {
		case empty
		case loading(modelID: String, task: Task<Model, Error>)
		case loaded(modelID: String, model: Model)
	}

	private let idleDelay: Duration
	private let clock: any Clock<Duration>
	private let load: Load
	private let didUnload: DidUnload

	private var state: State = .empty
	private var activeUses = 0
	private var idleTimer: Task<Void, Never>?
	/// Identifies the current timer, so a timer that was replaced just as it fired does nothing.
	private var idleTimerToken = 0

	public init(
		idleDelay: Duration,
		clock: any Clock<Duration> = ContinuousClock(),
		load: @escaping Load,
		didUnload: @escaping DidUnload
	) {
		self.idleDelay = idleDelay
		self.clock = clock
		self.load = load
		self.didUnload = didUnload
	}

	/// The model that is loaded and ready, if any. A model that is still loading is not reported.
	public var loadedModelID: String? {
		if case let .loaded(id, _) = state { return id }
		return nil
	}

	/// Loads `model` if needed and runs `body` with it. The idle timer is off until `body` returns.
	public func withModel<T: Sendable>(
		_ model: LocalModel,
		_ body: @Sendable (Model) async throws -> T
	) async throws -> T {
		activeUses += 1
		cancelIdleTimer()
		defer {
			activeUses -= 1
			if activeUses == 0 { startIdleTimer() }
		}
		let loaded = try await acquire(model)
		return try await body(loaded)
	}

	/// Releases the loaded model now (after any load in progress finishes), e.g. before deleting it.
	/// With `modelID`, only that model is released.
	public func unload(modelID: String? = nil) async {
		while let loading = loadingTask(), modelID == nil || modelID == loading.modelID {
			_ = try? await loading.task.value
		}
		guard let id = loadedModelID, modelID == nil || modelID == id else { return }
		await release()
	}

	// MARK: - Private

	/// What `acquire` does next. Decided in a plain function so that no copy of `state` (which
	/// holds the model) is alive across an `await`: a copy kept by a `switch` while `release()`
	/// runs would keep the old model's memory in use while the next one loads.
	private enum Step {
		case use(Model)
		case join(Task<Model, Error>)
		case waitForOtherLoad(Task<Model, Error>)
		case releaseOther
		case startLoad
	}

	private func nextStep(for modelID: String) -> Step {
		switch state {
		case let .loaded(id, loaded): return id == modelID ? .use(loaded) : .releaseOther
		case let .loading(id, task): return id == modelID ? .join(task) : .waitForOtherLoad(task)
		case .empty: return .startLoad
		}
	}

	private func acquire(_ model: LocalModel) async throws -> Model {
		while true {
			switch nextStep(for: model.id) {
			case let .use(loaded):
				return loaded
			case let .join(task):
				return try await task.value
			case let .waitForOtherLoad(task):
				// Another model is loading. Let it finish, then release it on the next pass.
				_ = try? await task.value
			case .releaseOther:
				await release()
			case .startLoad:
				let task = Task { try await self.runLoad(model) }
				state = .loading(modelID: model.id, task: task)
				return try await task.value
			}
		}
	}

	private func loadingTask() -> (modelID: String, task: Task<Model, Error>)? {
		if case let .loading(id, task) = state { return (id, task) }
		return nil
	}

	/// Runs the load and records the result before any waiter resumes, so they see the new state.
	private func runLoad(_ model: LocalModel) async throws -> Model {
		do {
			let loaded = try await load(model)
			state = .loaded(modelID: model.id, model: loaded)
			return loaded
		} catch {
			state = .empty
			throw error
		}
	}

	/// Drops the host's reference to the loaded model, then tells the app so it can clear caches.
	private func release() async {
		guard let id = loadedModelID else { return }
		state = .empty
		await didUnload(id)
	}

	private func startIdleTimer() {
		cancelIdleTimer()
		guard case .loaded = state else { return }
		idleTimerToken += 1
		let token = idleTimerToken
		let delay = idleDelay
		let clock = clock
		idleTimer = Task {
			do {
				try await clock.sleep(for: delay)
			} catch {
				return  // cancelled: the model was used again
			}
			await self.idleTimerFired(token: token)
		}
	}

	private func cancelIdleTimer() {
		idleTimer?.cancel()
		idleTimer = nil
		idleTimerToken += 1
	}

	private func idleTimerFired(token: Int) async {
		guard token == idleTimerToken, activeUses == 0 else { return }
		idleTimer = nil
		await release()
	}
}
