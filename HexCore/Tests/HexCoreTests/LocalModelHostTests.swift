import Dependencies
import XCTest
@testable import HexCore

/// Records what the host asked the app to do, in order.
private actor Events {
	private(set) var log: [String] = []
	func append(_ event: String) { log.append(event) }
	func count(_ event: String) -> Int { log.filter { $0 == event }.count }
}

/// Holds callers until the test opens it.
private actor Gate {
	private var isOpen = false
	private var waiters: [CheckedContinuation<Void, Never>] = []
	func wait() async {
		if isOpen { return }
		await withCheckedContinuation { waiters.append($0) }
	}
	func open() {
		isOpen = true
		waiters.forEach { $0.resume() }
		waiters = []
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
				if failLoads { throw LoadFailed() }
				return "container-\(model.id)"
			},
			didUnload: { id in await events.append("unload \(id)") }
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

	// Catches: Escape during a preload (phase 3 cancels the preload task) aborting the load,
	// so the transform that follows has to load again from scratch.
	func testCancellingAWaitingCallerKeepsTheLoad() async throws {
		let clock = TestClock()
		let events = Events()
		let gate = Gate()
		let host = makeHost(clock: clock, events: events, loadGate: gate)

		let preload = Task { try await host.withModel(gemma) { $0 } }
		await Task.megaYield()
		preload.cancel()
		await gate.open()
		_ = try? await preload.value

		let result = try await host.withModel(gemma) { $0 }
		XCTAssertEqual(result, "container-gemma4-e4b")
		let loads = await events.count("load gemma4-e4b")
		XCTAssertEqual(loads, 1)
	}
}
