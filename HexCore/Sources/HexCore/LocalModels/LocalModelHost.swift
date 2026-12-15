import Foundation

/// Keeps at most one local model in memory and decides when to load and release it.
///
/// - One model at a time: asking for a different model releases the current one before loading.
/// - A model is only released when nothing is using it: a release waits for the model's
///   current uses (including callers waiting for its load) to end, then reports `didUnload`.
/// - Single-flight: callers that ask for a model while it is loading wait for that load.
/// - Idle release: `idleDelay` after the last use finishes, the model is released. The timer
///   only runs while nothing is using the model; a new use cancels it.
/// - `unload(modelID:then:)` runs work (deleting the files) while no load of that model can start.
///
/// `Model` is whatever the app loads (an MLX `ModelContainer`); this type never looks inside it,
/// so the rules can be tested without MLX.
public actor LocalModelHost<Model: Sendable> {
	public typealias Load = @Sendable (LocalModel) async throws -> Model
	/// Called after the host has dropped its reference to the model with this ID and every use
	/// of it has ended.
	public typealias DidUnload = @Sendable (_ modelID: String) async -> Void

	private enum State {
		case empty
		case loading(modelID: String, task: Task<Model, Error>)
		case loaded(modelID: String, model: Model)
		/// The host no longer holds the model. `done` finishes once its uses have ended and
		/// `didUnload` has run.
		case releasing(modelID: String, done: Task<Void, Never>)
	}

	private let idleDelay: Duration
	private let clock: any Clock<Duration>
	private let load: Load
	private let didUnload: DidUnload

	private var state: State = .empty
	/// Calls inside `withModel`, waiting or using. The idle timer runs only when this is zero.
	private var activeCalls = 0
	/// Calls that hold, or are waiting for the load of, each model. A release waits for its
	/// model's count to reach zero.
	private var uses: [String: Int] = [:]
	private var usesEnded: [String: [CheckedContinuation<Void, Never>]] = [:]
	/// Model IDs whose files are being removed. No load of them starts until the removal ends.
	private var blocked: [String: Task<Void, Never>] = [:]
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

	/// The model that is loaded and ready, if any. A model that is loading or being released is
	/// not reported.
	public var loadedModelID: String? {
		if case let .loaded(id, _) = state { return id }
		return nil
	}

	/// Loads `model` if needed and runs `body` with it. The idle timer is off until `body` returns,
	/// and the model is not released while `body` runs.
	public func withModel<T: Sendable>(
		_ model: LocalModel,
		_ body: @Sendable (Model) async throws -> T
	) async throws -> T {
		activeCalls += 1
		cancelIdleTimer()
		defer {
			activeCalls -= 1
			if activeCalls == 0 { startIdleTimer() }
		}
		// `use` holds the model only inside its own scope, so by the time `endUse` runs (and may
		// let a release finish) this call no longer references the model.
		let outcome = try await use(model, body)
		endUse(model.id)
		return try outcome.get()
	}

	/// Releases the loaded model, after any load in progress finishes and the model's uses end,
	/// e.g. before deleting it. With `modelID`, only that model is released.
	public func unload(modelID: String? = nil) async {
		while true {
			switch nextUnloadStep(for: modelID) {
			case let .waitForLoad(task): _ = try? await task.value
			case let .waitForRelease(done): await done.value; return
			case .release: await release(); return
			case .nothing: return
			}
		}
	}

	/// Releases `modelID` as `unload(modelID:)` does, then runs `work` before any new load of that
	/// model can start. A `withModel` for it that arrives meanwhile waits until `work` has finished.
	public func unload(modelID: String, then work: @Sendable () async throws -> Void) async throws {
		while let other = blocked[modelID] {
			await other.value  // another removal of this model is running
		}
		let (gate, open) = Self.makeGate()
		blocked[modelID] = gate
		defer {
			blocked[modelID] = nil
			open()
		}
		await unload(modelID: modelID)
		try await work()
	}

	// MARK: - Acquire

	/// What `acquire` does next. Decided in a plain function so that no copy of `state` (which
	/// holds the model) is alive across an `await`: a copy kept by a `switch` while a release
	/// waits would keep the old model in memory while the next one loads.
	private enum Step {
		case use(Model)
		case join(Task<Model, Error>)
		case waitForOtherLoad(Task<Model, Error>)
		case waitForRelease(Task<Void, Never>)
		case waitForRemoval(Task<Void, Never>)
		case releaseOther
		case startLoad
	}

	private func nextStep(for modelID: String) -> Step {
		if let removal = blocked[modelID] { return .waitForRemoval(removal) }
		switch state {
		case let .loaded(id, loaded): return id == modelID ? .use(loaded) : .releaseOther
		case let .loading(id, task): return id == modelID ? .join(task) : .waitForOtherLoad(task)
		case let .releasing(_, done): return .waitForRelease(done)
		case .empty: return .startLoad
		}
	}

	private func use<T: Sendable>(
		_ model: LocalModel,
		_ body: @Sendable (Model) async throws -> T
	) async throws -> Result<T, Error> {
		let loaded = try await acquire(model)
		do {
			return .success(try await body(loaded))
		} catch {
			return .failure(error)
		}
	}

	/// Returns the model with one use counted for it. Throws if the load fails, or with
	/// `CancellationError` if the caller is cancelled before it would join, start or make room for
	/// a load. No use is left counted when it throws.
	private func acquire(_ model: LocalModel) async throws -> Model {
		while true {
			switch nextStep(for: model.id) {
			case let .use(loaded):
				beginUse(model.id)
				return loaded
			case let .join(task):
				// A caller cancelled while it waited (for a release or a removal) stops here
				// instead of waiting on, or starting, a multi-GB load its body would discard.
				try Task.checkCancellation()
				// Counted before waiting, so a switch that arrives during the load waits for
				// this caller too instead of releasing the model before it is used.
				return try await awaitLoad(task, modelID: model.id)
			case let .waitForOtherLoad(task):
				_ = try? await task.value  // then release it on the next pass
			case let .waitForRelease(done):
				await done.value
			case let .waitForRemoval(removal):
				await removal.value
			case .releaseOther:
				try Task.checkCancellation()  // don't evict the other model for a cancelled caller
				await release()
			case .startLoad:
				try Task.checkCancellation()
				let task = Task { try await self.runLoad(model) }
				state = .loading(modelID: model.id, task: task)
				return try await awaitLoad(task, modelID: model.id)
			}
		}
	}

	private func awaitLoad(_ task: Task<Model, Error>, modelID: String) async throws -> Model {
		beginUse(modelID)
		do {
			return try await task.value
		} catch {
			endUse(modelID)
			throw error
		}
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

	// MARK: - Uses and release

	private func beginUse(_ modelID: String) {
		uses[modelID, default: 0] += 1
	}

	private func endUse(_ modelID: String) {
		let remaining = (uses[modelID] ?? 1) - 1
		uses[modelID] = remaining > 0 ? remaining : nil
		if remaining <= 0 {
			usesEnded.removeValue(forKey: modelID)?.forEach { $0.resume() }
		}
	}

	private enum UnloadStep {
		case waitForLoad(Task<Model, Error>)
		case waitForRelease(Task<Void, Never>)
		case release
		case nothing
	}

	private func nextUnloadStep(for modelID: String?) -> UnloadStep {
		switch state {
		case let .loading(id, task) where modelID == nil || modelID == id: return .waitForLoad(task)
		case let .releasing(id, done) where modelID == nil || modelID == id: return .waitForRelease(done)
		case let .loaded(id, _) where modelID == nil || modelID == id: return .release
		default: return .nothing
		}
	}

	/// Drops the host's reference to the loaded model, waits for its uses to end, then tells the
	/// app so it can clear caches. Callers that arrive meanwhile wait for all of this.
	private func release() async {
		guard let id = loadedModelID else { return }
		let done = Task { await self.finishRelease(id) }
		state = .releasing(modelID: id, done: done)
		await done.value
	}

	private func finishRelease(_ modelID: String) async {
		while (uses[modelID] ?? 0) > 0 {
			await withCheckedContinuation { usesEnded[modelID, default: []].append($0) }
		}
		await didUnload(modelID)
		state = .empty
	}

	// MARK: - Idle timer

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
		guard token == idleTimerToken, activeCalls == 0 else { return }
		idleTimer = nil
		await release()
	}

	// MARK: - Helpers

	/// A task that finishes when `open` is called.
	private static func makeGate() -> (Task<Void, Never>, @Sendable () -> Void) {
		let (stream, continuation) = AsyncStream<Void>.makeStream()
		let gate = Task {
			for await _ in stream {}
		}
		return (gate, { continuation.finish() })
	}
}
