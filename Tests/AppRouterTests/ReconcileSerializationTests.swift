import Foundation
import Testing
@testable import AppRouter
@testable import AppRouterCore

/// Registry whose every handler change takes a while, the way a macOS approval prompt does, and that records how many changes were ever in flight at once.
private final class SlowRegistry: HandlerRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var current: [String: String]
    private var inFlight = 0
    private var _maxInFlight = 0
    private var _calls = 0
    private let selfID: String

    init(current: [String: String], selfID: String) {
        self.current = current
        self.selfID = selfID
    }

    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    var calls: Int { lock.withLock { _calls } }

    func currentDefaultHandler(forUTI uti: String) -> String? { lock.withLock { current[uti] } }
    func currentDefaultHandler(forScheme scheme: String) -> String? { lock.withLock { current[scheme] } }

    private func change(_ key: String, to owner: String) async {
        lock.withLock {
            inFlight += 1
            _calls += 1
            _maxInFlight = max(_maxInFlight, inFlight)
        }
        try? await Task.sleep(for: .milliseconds(60))
        lock.withLock {
            inFlight -= 1
            current[key] = owner
        }
    }

    func setDefaultHandler(forUTI uti: String) async throws { await change(uti, to: selfID) }
    func setDefaultHandler(forScheme scheme: String) async throws { await change(scheme, to: selfID) }
    func restoreDefaultHandler(forUTI uti: String, toBundleID bundleID: String) async throws { await change(uti, to: bundleID) }
    func restoreDefaultHandler(forScheme scheme: String, toBundleID bundleID: String) async throws {
        await change(scheme, to: bundleID)
    }
}

private final class CountingStateStore: HandlerStateStore, @unchecked Sendable {
    var state = HandlerState()
    var loads = 0
    func load() -> HandlerState { loads += 1; return state }
    func save(_ newState: HandlerState) { state = newState }
}

/// Handler reconciliation must never overlap (audit 20261111, Concurrency): two passes each saving their own snapshot of handler-state.json used to erase prior-handler records.
@MainActor
@Suite struct ReconcileSerializationTests {
    private let selfID = "com.jsglazer.app-router"

    private func config(_ extensions: [String]) -> RouterConfig {
        var ext: [String: [TargetConfig]] = [:]
        for name in extensions { ext[name] = [TargetConfig(name: name, app: "/\(name).app")] }
        return RouterConfig(extensions: ext)
    }

    private func makeController(registry: SlowRegistry, store: CountingStateStore) -> AppController {
        AppController(
            store: ConfigStore(initial: RouterConfig()),
            configURL: URL(fileURLWithPath: "/tmp/app-router-test/config.jsonc"),
            registry: registry,
            stateStore: store,
            selfBundleID: selfID,
            declaredUTIs: { ["public.json", "public.html"] },
            declaredSchemes: { [] }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test func overlappingRequestsRunOneAtATimeAndCoalesce() async throws {
        let registry = SlowRegistry(current: ["public.json": "com.macromates.textmate", "public.html": "com.barebones.bbedit"], selfID: selfID)
        let store = CountingStateStore()
        let controller = makeController(registry: registry, store: store)

        // Pass A starts and suspends inside its first (slow) handler change…
        let first = Task { await controller.reconcileHandlers(for: config(["json"])) }
        try await waitUntil { registry.calls > 0 }
        // …while launch, a hot-reload and the menu action all ask for more.
        let second = Task { await controller.reconcileHandlers(for: config(["html"])) }
        let third = Task { await controller.reconcileHandlers(for: config(["json", "html"])) }

        let resultA = await first.value
        let resultB = await second.value
        let resultC = await third.value

        #expect(registry.maxInFlight == 1)
        // A, then one coalesced follow-up with the newest config (C); B's config never runs on its own.
        #expect(store.loads == 2)
        #expect(resultA.registered == 1)
        #expect(resultB == resultC)
        #expect(resultC.registered == 1)
        // Both prior handlers survive. Interleaved passes used to lose one of these.
        #expect(store.state.utis == ["public.json": "com.macromates.textmate", "public.html": "com.barebones.bbedit"])
    }

    @Test func laterRequestAfterCompletionRunsNormally() async {
        let registry = SlowRegistry(current: ["public.json": "com.macromates.textmate"], selfID: selfID)
        let store = CountingStateStore()
        let controller = makeController(registry: registry, store: store)

        _ = await controller.reconcileHandlers(for: config(["json"]))
        let again = await controller.reconcileHandlers(for: config(["json"]))

        #expect(store.loads == 2)
        #expect(again.registered == 0) // already owned
        #expect(store.state.utis["public.json"] == "com.macromates.textmate")
    }
}
