import Dependencies
import XCTest
@testable import HexCore

/// Records what the host asked the app to do, in order.
private actor Events {
	private(set) var log: [String] = []
	func append(_ event: String) { log.append(event) }
	func count(_ event: String) -> Int { log.filter { $0 == event }.count }
}

/// Holds callers until the test opens it. A cancelled caller stops waiting, so code that runs in
/// a cancelled task notices (see `testCancellingAWaitingCallerKeepsTheLoad`).
private actor Gate {
	private var isOpen = false
	private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
	private var nextID = 0

	func wait() async {
		if isOpen { return }
		let id = nextID
		nextID += 1
		await withTaskCancellationHandler {
			await withCheckedContinuation { continuation in
				if isOpen || Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
			}
		} onCancel: {
			Task { await self.release(id) }
		}
	}

	func open() {
		isOpen = true
		waiters.values.forEach { $0.resume() }
		waiters = [:]
	}

	private func release(_ id: Int) {
		waiters.removeValue(forKey: id)?.resume()
	}
}

/// Stands in for an MLX container: a class, so the test can see when the last reference goes.
private final class FakeContainer: Sendable {
	let id: String
	init(id: String) { self.id = id }
}

/// Weak references to every container loaded, to check what is still alive at unload time.
private final class Liveness: @unchecked Sendable {
	private let lock = NSLock()
	private var containers: [String: [WeakContainer]] = [:]
	private struct WeakContainer { weak var value: FakeContainer? }

	func track(_ container: FakeContainer) {
		lock.withLock { containers[container.id, default: []].append(WeakContainer(value: container)) }
	}

	func isAlive(_ id: String) -> Bool {
		lock.withLock { (containers[id] ?? []).contains { $0.value != nil } }
	}
}

private struct LoadFailed: Error {}

private let gemma = LocalModelCatalog.model(id: "gemma4-e4b")!
private let mistral = LocalModelCatalog.model(id: "mistral-small-3.2")!

final class LocalModelHostTests: XCTestCase {
	private func makeHost(
		clock: TestClock<Duration>,
		events: Events,
		loadGate: Gate? = nil,
		failLoads: Bool = false
	) -> LocalModelHost<String> {
		LocalModelHost<String>(
			idleDelay: .seconds(600),
			clock: clock,
			load: { model in
				await events.append("load \(model.id)")
				if let loadGate { await loadGate.wait() }
				if Task.isCancelled {
					// The load ran in a cancelled task: a host tied it to some caller's cancellation.
					await events.append("load \(model.id) cancelled")
					throw CancellationError()
				}
				if failLoads { throw LoadFailed() }
				return "container-\(model.id)"
			},
			didUnload: { id in await events.append("unload \(id)") }
		)
	}

	/// A host over class containers that records loads and whether the container was still
	/// alive when `didUnload` ran.
	private func makeTrackedHost(clock: TestClock<Duration>, events: Events, liveness: Liveness) -> LocalModelHost<FakeContainer> {
		LocalModelHost<FakeContainer>(
			idleDelay: .seconds(600),
			clock: clock,
			load: { model in
				await events.append("load \(model.id)")
				let container = FakeContainer(id: model.id)
				liveness.track(container)
				return container
			},
			didUnload: { id in await events.append("unload \(id) alive=\(liveness.isAlive(id))") }
		)
	}

	// Catches: a transform arriving during a preload starting a second load of the same model.
	func testConcurrentCallsShareOneLoad() async throws {
		let clock = TestClock()
		let events = Events()
		let gate = Gate()
		let host = makeHost(clock: clock, events: events, loadGate: gate)

		async let preload = host.withModel(gemma) { $0 }
		async let transform = host.withModel(gemma) { $0 }
		await Task.megaYield()
		await gate.open()
		let results = try await [preload, transform]

		XCTAssertEqual(results, ["container-gemma4-e4b", "container-gemma4-e4b"])
		let loads = await events.count("load gemma4-e4b")
		XCTAssertEqual(loads, 1)
		let loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")
	}

	// Catches: a loaded model being loaded again for every transform.
	func testLoadedModelIsReused() async throws {
		let events = Events()
		let host = makeHost(clock: TestClock(), events: events)
		_ = try await host.withModel(gemma) { $0 }
		_ = try await host.withModel(gemma) { $0 }
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b"])
	}

	// Catches: two models in memory at once (Gemma plus Mistral is about 19 GB).
	func testSwitchingModelsUnloadsTheFirstBeforeLoading() async throws {
		let events = Events()
		let host = makeHost(clock: TestClock(), events: events)
		_ = try await host.withModel(gemma) { $0 }
		let result = try await host.withModel(mistral) { $0 }
		XCTAssertEqual(result, "container-mistral-small-3.2")
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b", "load mistral-small-3.2"])
	}

	// Catches: asking for model B while A is still loading leaving A in memory, or loading both.
	func testSwitchingDuringALoadWaitsThenUnloads() async throws {
		let clock = TestClock()
		let events = Events()
		let gate = Gate()
		let host = makeHost(clock: clock, events: events, loadGate: gate)

		async let first = host.withModel(gemma) { $0 }
		await Task.megaYield()
		async let second = host.withModel(mistral) { $0 }
		await Task.megaYield()
		await gate.open()
		let results = try await [first, second]

		XCTAssertEqual(results, ["container-gemma4-e4b", "container-mistral-small-3.2"])
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b", "load mistral-small-3.2"])
	}

	// Catches: the model staying in memory forever, or being released before 10 minutes.
	func testIdleUnloadAfterTenMinutes() async throws {
		let clock = TestClock()
		let events = Events()
		let host = makeHost(clock: clock, events: events)
		_ = try await host.withModel(gemma) { $0 }

		await Task.megaYield()
		await clock.advance(by: .seconds(599))
		await Task.megaYield()
		var loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")

		await clock.advance(by: .seconds(1))
		await Task.megaYield()
		loaded = await host.loadedModelID
		XCTAssertNil(loaded)
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b"])
	}

	// Catches: the idle timer releasing the model in the middle of a long generation.
	func testIdleTimerDoesNotRunDuringAUse() async throws {
		let clock = TestClock()
		let events = Events()
		let host = makeHost(clock: clock, events: events)
		let generation = Gate()

		_ = try await host.withModel(gemma) { $0 }  // starts a timer
		let longUse = Task { try await host.withModel(gemma) { _ in await generation.wait() } }
		await Task.megaYield()
		await clock.advance(by: .seconds(700))
		await Task.megaYield()
		var loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b", "still generating, must stay loaded")

		await generation.open()
		try await longUse.value
		await Task.megaYield()
		await clock.advance(by: .seconds(599))
		await Task.megaYield()
		loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b", "timed from the end of the last use")

		await clock.advance(by: .seconds(1))
		await Task.megaYield()
		loaded = await host.loadedModelID
		XCTAssertNil(loaded)
	}

	// Catches: the timer from an earlier use firing after a newer use restarted it.
	func testEachUseRestartsTheTimer() async throws {
		let clock = TestClock()
		let events = Events()
		let host = makeHost(clock: clock, events: events)
		_ = try await host.withModel(gemma) { $0 }
		await Task.megaYield()
		await clock.advance(by: .seconds(300))
		_ = try await host.withModel(gemma) { $0 }
		await Task.megaYield()
		await clock.advance(by: .seconds(300))
		await Task.megaYield()
		var loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")

		await clock.advance(by: .seconds(300))
		await Task.megaYield()
		loaded = await host.loadedModelID
		XCTAssertNil(loaded)
		let unloads = await events.count("unload gemma4-e4b")
		XCTAssertEqual(unloads, 1)
	}

	// Catches: a failed load being cached, so every later transform fails without retrying.
	func testFailedLoadIsNotKept() async throws {
		let events = Events()
		let host = makeHost(clock: TestClock(), events: events, failLoads: true)
		for _ in 0 ..< 2 {
			do {
				_ = try await host.withModel(gemma) { $0 }
				XCTFail("expected the load to fail")
			} catch {
				XCTAssertTrue(error is LoadFailed)
			}
		}
		let loads = await events.count("load gemma4-e4b")
		XCTAssertEqual(loads, 2)
		let loaded = await host.loadedModelID
		XCTAssertNil(loaded)
	}

	// Catches: deleting one model's files while it is still loaded, or unloading an unrelated model.
	func testExplicitUnloadTargetsOneModel() async throws {
		let events = Events()
		let host = makeHost(clock: TestClock(), events: events)
		_ = try await host.withModel(gemma) { $0 }

		await host.unload(modelID: mistral.id)
		var loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")

		await host.unload(modelID: gemma.id)
		loaded = await host.loadedModelID
		XCTAssertNil(loaded)
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b"])
	}

	// Catches: the host still holding the old model when it reports the unload, so MLX's
	// clearCache runs too early and both models are in memory while the next one loads.
	func testModelIsReleasedBeforeDidUnloadRuns() async throws {
		let clock = TestClock()
		let liveness = Liveness()
		let events = Events()
		let host = LocalModelHost<FakeContainer>(
			idleDelay: .seconds(600),
			clock: clock,
			load: { model in
				let container = FakeContainer(id: model.id)
				liveness.track(container)
				return container
			},
			didUnload: { id in
				await events.append("unload \(id) alive=\(liveness.isAlive(id))")
			}
		)

		// Switching models.
		_ = try await host.withModel(gemma) { $0.id }
		_ = try await host.withModel(mistral) { $0.id }
		// Explicit unload.
		await host.unload(modelID: mistral.id)
		// Idle timer.
		_ = try await host.withModel(gemma) { $0.id }
		await Task.megaYield()
		await clock.advance(by: .seconds(600))
		await Task.megaYield()

		let log = await events.log
		XCTAssertEqual(log, [
			"unload gemma4-e4b alive=false",
			"unload mistral-small-3.2 alive=false",
			"unload gemma4-e4b alive=false",
		])
	}

	// Catches: Escape during a preload (phase 3 cancels the preload task) aborting the shared
	// load, so the transform that follows has to load again from scratch. The fake load notices
	// cancellation, so a host that runs the load in the first caller's task fails this test.
	func testCancellingAWaitingCallerKeepsTheLoad() async throws {
		let clock = TestClock()
		let events = Events()
		let gate = Gate()
		let host = makeHost(clock: clock, events: events, loadGate: gate)

		let preload = Task { try await host.withModel(gemma) { $0 } }
		await Task.megaYield()
		preload.cancel()
		await Task.megaYield()
		await gate.open()
		_ = try? await preload.value

		let result = try await host.withModel(gemma) { $0 }
		XCTAssertEqual(result, "container-gemma4-e4b")
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b"], "one load, not cancelled, and reused")
		let loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")
	}

	// Catches: a switch releasing the old model while a transform is still generating with it,
	// which clears MLX's cache under a live model and puts two models in memory.
	func testSwitchWaitsForTheOldModelsUseToEnd() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		let generation = Gate()

		let inUse = Task { try await host.withModel(gemma) { _ in await generation.wait() } }
		await Task.megaYield()
		let switching = Task { try await host.withModel(mistral) { $0.id } }
		await Task.megaYield()
		var log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b"], "no release and no second load while Gemma is in use")

		await generation.open()
		try await inUse.value
		let result = try await switching.value
		XCTAssertEqual(result, "mistral-small-3.2")
		log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b alive=false", "load mistral-small-3.2"])
	}

	// Catches: delete's unload clearing the cache under a transform that is still running.
	func testExplicitUnloadWaitsForTheUseToEnd() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		let generation = Gate()

		let inUse = Task { try await host.withModel(gemma) { _ in await generation.wait() } }
		await Task.megaYield()
		let unload = Task { await host.unload(modelID: gemma.id) }
		await Task.megaYield()
		var log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b"], "no release while Gemma is in use")

		await generation.open()
		try await inUse.value
		await unload.value
		log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b alive=false"])
		let loaded = await host.loadedModelID
		XCTAssertNil(loaded)
	}

	// Catches: a transform loading the model again from a folder that delete is still removing.
	func testNoLoadStartsWhileTheRemovalRuns() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		let removal = Gate()
		_ = try await host.withModel(gemma) { $0.id }

		let delete = Task {
			try await host.unload(modelID: gemma.id) {
				await events.append("removal started")
				await removal.wait()
				await events.append("removal done")
			}
		}
		await Task.megaYield()
		let late = Task { try await host.withModel(gemma) { $0.id } }
		await Task.megaYield()
		var log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b alive=false", "removal started"])

		await removal.open()
		try await delete.value
		_ = try await late.value
		log = await events.log
		XCTAssertEqual(log, [
			"load gemma4-e4b", "unload gemma4-e4b alive=false", "removal started", "removal done", "load gemma4-e4b",
		])
	}

	// Catches: a caller cancelled while it waits for the old model's release going on to load its
	// model anyway (a multi-GB load whose result is thrown away).
	func testCancelledWaiterForAReleaseStartsNoLoad() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		let generation = Gate()

		let inUse = Task { try await host.withModel(gemma) { _ in await generation.wait() } }
		await Task.megaYield()
		let switching = Task { try await host.withModel(mistral) { $0.id } }
		await Task.megaYield()
		switching.cancel()
		await Task.megaYield()
		await generation.open()
		try await inUse.value
		do {
			_ = try await switching.value
			XCTFail("expected cancellation")
		} catch {
			XCTAssertTrue(error is CancellationError, "got \(error)")
		}
		await Task.megaYield()
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b alive=false"], "no Mistral load")
	}

	// Catches: a caller cancelled while delete removes the files loading the model right after.
	func testCancelledWaiterForARemovalStartsNoLoad() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		let removal = Gate()
		_ = try await host.withModel(gemma) { $0.id }

		let delete = Task { try await host.unload(modelID: gemma.id) { await removal.wait() } }
		await Task.megaYield()
		let late = Task { try await host.withModel(gemma) { $0.id } }
		await Task.megaYield()
		late.cancel()
		await Task.megaYield()
		await removal.open()
		try await delete.value
		do {
			_ = try await late.value
			XCTFail("expected cancellation")
		} catch {
			XCTAssertTrue(error is CancellationError, "got \(error)")
		}
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b", "unload gemma4-e4b alive=false"], "no load after the removal")
		let loaded = await host.loadedModelID
		XCTAssertNil(loaded)
	}

	// Catches: an already cancelled caller evicting the loaded model to make room for a load it
	// will never use.
	func testCancelledCallerDoesNotEvictTheLoadedModel() async throws {
		let events = Events()
		let liveness = Liveness()
		let host = makeTrackedHost(clock: TestClock(), events: events, liveness: liveness)
		_ = try await host.withModel(gemma) { $0.id }

		let cancelled = Task { try await host.withModel(mistral) { $0.id } }
		cancelled.cancel()
		do {
			_ = try await cancelled.value
			XCTFail("expected cancellation")
		} catch {
			XCTAssertTrue(error is CancellationError, "got \(error)")
		}
		let log = await events.log
		XCTAssertEqual(log, ["load gemma4-e4b"], "Gemma stays loaded")
		let loaded = await host.loadedModelID
		XCTAssertEqual(loaded, "gemma4-e4b")
	}

	// Catches: an already cancelled caller joining a load in progress and holding a use that a
	// switch would then have to wait for.
	func testCancelledCallerDoesNotJoinALoad() async throws {
		let clock = TestClock()
		let events = Events()
		let gate = Gate()
		let host = makeHost(clock: clock, events: events, loadGate: gate)

		let first = Task { try await host.withModel(gemma) { $0 } }
		await Task.megaYield()
		let cancelled = Task { try await host.withModel(gemma) { $0 } }
		cancelled.cancel()
		await Task.megaYield()
		// Open the load before waiting on the cancelled caller, so a host that lets it join
		// fails this test (it gets the model) instead of hanging it.
		await gate.open()
		do {
			_ = try await cancelled.value
			XCTFail("expected cancellation")
		} catch {
			XCTAssertTrue(error is CancellationError, "got \(error)")
		}
		let result = try await first.value
		XCTAssertEqual(result, "container-gemma4-e4b")
		let loads = await events.count("load gemma4-e4b")
		XCTAssertEqual(loads, 1)
	}
}
