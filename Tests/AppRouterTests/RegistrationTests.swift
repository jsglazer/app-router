import Foundation
import Testing
import UniformTypeIdentifiers
@testable import AppRouter
@testable import AppRouterCore

/// Mock Launch Services registry: records what it was asked to set / restore and can fail
/// selected types to simulate a denied prompt (audit H2/C1, Update02).
private final class MockRegistry: HandlerRegistry, @unchecked Sendable {
    var currentUTI: [String: String]
    var currentScheme: [String: String]
    var failUTIs: Set<String>
    /// Types whose restore throws (a denied prompt, or the prior app was uninstalled).
    var failRestores: Set<String> = []
    private(set) var setUTIs: [String] = []
    private(set) var setSchemes: [String] = []
    private(set) var restoredUTIs: [(uti: String, bundle: String)] = []
    private(set) var restoredSchemes: [(scheme: String, bundle: String)] = []

    init(currentUTI: [String: String] = [:], currentScheme: [String: String] = [:], failUTIs: Set<String> = []) {
        self.currentUTI = currentUTI
        self.currentScheme = currentScheme
        self.failUTIs = failUTIs
    }

    func currentDefaultHandler(forUTI uti: String) -> String? { currentUTI[uti] }
    func currentDefaultHandler(forScheme scheme: String) -> String? { currentScheme[scheme] }
    func setDefaultHandler(forUTI uti: String) async throws {
        if failUTIs.contains(uti) { throw ConfigError("denied") }
        setUTIs.append(uti)
    }
    func setDefaultHandler(forScheme scheme: String) async throws { setSchemes.append(scheme) }
    func restoreDefaultHandler(forUTI uti: String, toBundleID bundleID: String) async throws {
        if failRestores.contains(uti) { throw ConfigError("restore denied") }
        restoredUTIs.append((uti, bundleID))
    }
    func restoreDefaultHandler(forScheme scheme: String, toBundleID bundleID: String) async throws {
        if failRestores.contains(scheme) { throw ConfigError("restore denied") }
        restoredSchemes.append((scheme, bundleID))
    }
}

private final class MemoryStateStore: HandlerStateStore, @unchecked Sendable {
    var state = HandlerState()
    func load() -> HandlerState { state }
    func save(_ s: HandlerState) { state = s }
}

/// The config-driven reconciliation contract (Update02): app-router becomes the default
/// handler for exactly the extensions/schemes the config uses — never an over-broad
/// supertype — and relinquishes types the config no longer references.
@MainActor
@Suite struct RegistrationTests {

    // System-declared UTIs that `UTType(filenameExtension:)` resolves deterministically.
    private let jsonUTI = "public.json"
    private let htmlUTI = "public.html"

    private func makeController(
        registry: MockRegistry,
        stateStore: MemoryStateStore,
        selfID: String,
        declaredUTIs: [String] = ["public.json", "public.html", "com.adobe.pdf"],
        declaredSchemes: [String] = ["http", "https"]
    ) -> AppController {
        AppController(
            store: ConfigStore(initial: RouterConfig()),
            configURL: URL(fileURLWithPath: "/tmp/app-router-test/config.jsonc"),
            registry: registry,
            stateStore: stateStore,
            selfBundleID: selfID,
            declaredUTIs: { declaredUTIs },
            declaredSchemes: { declaredSchemes }
        )
    }

    private func config(extensions: [String], urls: Bool = false) -> RouterConfig {
        var ext: [String: [TargetConfig]] = [:]
        for e in extensions { ext[e] = [TargetConfig(name: e, app: "/\(e).app")] }
        let rules = urls ? [URLRule(match: "example\\.com", targets: [TargetConfig(name: "B", browser: "/B.app")])] : []
        return RouterConfig(extensions: ext, urls: rules)
    }

    @Test func registersConfigExtensionAndRecordsPriorHandler() async {
        let registry = MockRegistry(currentUTI: [jsonUTI: "com.macromates.textmate"])
        let state = MemoryStateStore()
        let controller = makeController(registry: registry, stateStore: state, selfID: "com.jsglazer.app-router")

        let result = await controller.reconcileHandlers(for: config(extensions: ["json"]))

        #expect(result.registered == 1)
        #expect(result.restored == 0)
        #expect(result.failed == 0)
        #expect(result.unsupported.isEmpty)
        #expect(registry.setUTIs == [jsonUTI])
        // The prior handler was recorded so the C1 fallback can dispatch back to it.
        #expect(state.state.utis[jsonUTI] == "com.macromates.textmate")
    }

    @Test func skipsTypeAlreadyOwnedBySelf() async {
        let selfID = "com.jsglazer.app-router"
        let registry = MockRegistry(currentUTI: [jsonUTI: selfID])
        let state = MemoryStateStore()
        let controller = makeController(registry: registry, stateStore: state, selfID: selfID)

        let result = await controller.reconcileHandlers(for: config(extensions: ["json"]))

        #expect(result.registered == 0)
        #expect(registry.setUTIs.isEmpty)
        // Must NOT record ourselves as the previous handler — that would reintroduce C1.
        #expect(state.state.utis.isEmpty)
    }

    @Test func restoresPriorHandlerWhenExtensionRemoved() async {
        let selfID = "com.jsglazer.app-router"
        // app-router currently owns .json and recorded TextMate as the prior handler…
        let registry = MockRegistry(currentUTI: [jsonUTI: selfID])
        let state = MemoryStateStore()
        state.state.utis[jsonUTI] = "com.macromates.textmate"
        let controller = makeController(registry: registry, stateStore: state, selfID: selfID)

        // …but the new config no longer references json.
        let result = await controller.reconcileHandlers(for: config(extensions: ["html"]))

        #expect(result.registered == 1)   // html taken over
        #expect(result.restored == 1)     // json handed back
        #expect(registry.restoredUTIs.count == 1)
        #expect(registry.restoredUTIs.first?.uti == jsonUTI)
        #expect(registry.restoredUTIs.first?.bundle == "com.macromates.textmate")
        // The recorded prior for json is cleared; html's prior isn't recorded (had none).
        #expect(state.state.utis[jsonUTI] == nil)
    }

    @Test func registersExtensionWhoseTypeIsNotExplicitlyDeclared() async {
        // .png resolves to public.png, which is not in the declared set. The catch-all
        // public.data document type (Update007) lets app-router claim it anyway.
        let registry = MockRegistry()
        let state = MemoryStateStore()
        let controller = makeController(registry: registry, stateStore: state, selfID: "self")

        let result = await controller.reconcileHandlers(for: config(extensions: ["png"]))

        #expect(result.registered == 1)
        #expect(registry.setUTIs == ["public.png"])
        #expect(result.unsupported.isEmpty)
    }

    @Test func registersDynamicTypeForUnknownExtension() async throws {
        // An extension macOS has no real type for resolves to a dyn.* UTI; it must be
        // claimed directly instead of being reported as needing an app update.
        let ext = "zqxrouterprobe"
        let dyn = try #require(UTType(filenameExtension: ext))
        try #require(dyn.isDynamic)
        let registry = MockRegistry()
        let controller = makeController(registry: registry, stateStore: MemoryStateStore(), selfID: "self")

        let result = await controller.reconcileHandlers(for: config(extensions: [ext]))

        #expect(registry.setUTIs == [dyn.identifier])
        #expect(result.unsupported.isEmpty)
    }

    @Test func ownsPreferredTypeAndDeclaredAlternatesOnly() {
        let owned = HandlerReconciler.ownedUTIs(
            candidates: ["public.mpeg-2-transport-stream", "com.microsoft.typescript", "x.undeclared"],
            declared: ["com.microsoft.typescript"]
        )
        #expect(owned == ["public.mpeg-2-transport-stream", "com.microsoft.typescript"])
    }

    @Test func neverOwnsOverBroadTypeEvenWhenPreferredOrDeclared() {
        #expect(HandlerReconciler.ownedUTIs(candidates: ["public.data"], declared: []).isEmpty)
        #expect(HandlerReconciler.ownedUTIs(candidates: ["public.text", "public.plain-text"], declared: ["public.text"]).isEmpty)
        #expect(HandlerReconciler.ownedUTIs(candidates: ["public.content", "public.json"], declared: ["public.json"]) == ["public.json"])
    }

    @Test func registersPlainTextWhenConfigRoutesTxt() async {
        // .txt → public.plain-text: claimed only because the config routes txt and the
        // type is declared in Info.plist.
        let registry = MockRegistry(currentUTI: ["public.plain-text": "com.apple.TextEdit"])
        let state = MemoryStateStore()
        let controller = makeController(
            registry: registry, stateStore: state, selfID: "self",
            declaredUTIs: ["public.plain-text", "public.json"]
        )

        let result = await controller.reconcileHandlers(for: config(extensions: ["txt"]))

        #expect(registry.setUTIs == ["public.plain-text"])
        #expect(result.unsupported.isEmpty)
        #expect(state.state.utis["public.plain-text"] == "com.apple.TextEdit")
    }

    @Test func refusesOverBroadUTIEvenIfDeclared() async {
        // .txt must never be claimed through a supertype such as public.text, even if one
        // is declared: only the extension's own concrete type counts.
        let registry = MockRegistry()
        let state = MemoryStateStore()
        let controller = makeController(
            registry: registry, stateStore: state, selfID: "self",
            declaredUTIs: ["public.text", "public.json"]
        )

        let result = await controller.reconcileHandlers(for: config(extensions: ["txt"]))

        // Only the concrete type is claimed, never the declared supertype.
        #expect(registry.setUTIs == ["public.plain-text"])
        #expect(!registry.setUTIs.contains("public.text"))
        #expect(result.unsupported.isEmpty)
    }

    @Test func registersSchemesOnlyWhenConfigHasURLRules() async {
        let selfID = "self"
        // With URL rules present, the declared schemes are claimed.
        let withURLs = MockRegistry(currentScheme: ["https": "com.apple.Safari", "http": "com.apple.Safari"])
        let stateA = MemoryStateStore()
        let controllerA = makeController(registry: withURLs, stateStore: stateA, selfID: selfID)
        let a = await controllerA.reconcileHandlers(for: config(extensions: [], urls: true))
        #expect(Set(withURLs.setSchemes) == ["http", "https"])
        #expect(a.registered == 2)

        // With no URL rules, app-router does not claim the browser role.
        let noURLs = MockRegistry(currentScheme: ["https": "com.apple.Safari"])
        let stateB = MemoryStateStore()
        let controllerB = makeController(registry: noURLs, stateStore: stateB, selfID: selfID)
        _ = await controllerB.reconcileHandlers(for: config(extensions: ["json"], urls: false))
        #expect(noURLs.setSchemes.isEmpty)
    }

    @Test func countsFailuresWithoutStopping() async {
        // json fails (denied prompt); html must still be attempted.
        let registry = MockRegistry(currentUTI: [jsonUTI: "x", htmlUTI: "y"], failUTIs: [jsonUTI])
        let state = MemoryStateStore()
        let controller = makeController(registry: registry, stateStore: state, selfID: "self")

        let result = await controller.reconcileHandlers(for: config(extensions: ["json", "html"]))

        #expect(result.failed == 1)
        #expect(result.registered == 1)
        #expect(registry.setUTIs == [htmlUTI])
        #expect(result.failedTypes == [jsonUTI])
    }

    @Test func extensionsDifferingOnlyByCaseAreRegisteredOnce() async {
        let registry = MockRegistry()
        let controller = makeController(registry: registry, stateStore: MemoryStateStore(), selfID: "self")

        let result = await controller.reconcileHandlers(for: config(extensions: ["PNG", "png"]))

        #expect(registry.setUTIs == ["public.png"])
        #expect(result.unsupported.isEmpty)
    }

    /// `.md` has two declared types here; which one is preferred varies by Mac, so the test
    /// asks the system rather than hard-coding it.
    @Test func onlyFailingThePreferredTypeCountsAsAFailure() async throws {
        let declared = ["public.markdown", "net.daringfireball.markdown"]
        let preferred = try #require(UTType(filenameExtension: "md")?.identifier)
        try #require(declared.contains(preferred))
        let secondary = try #require(declared.first { $0 != preferred })

        let failsSecondary = MockRegistry(failUTIs: [secondary])
        let a = await makeController(registry: failsSecondary, stateStore: MemoryStateStore(), selfID: "self", declaredUTIs: declared)
            .reconcileHandlers(for: config(extensions: ["md"]))
        #expect(a.failed == 0)
        #expect(a.failedTypes.isEmpty)
        #expect(failsSecondary.setUTIs == [preferred])

        let failsPreferred = MockRegistry(failUTIs: [preferred])
        let b = await makeController(registry: failsPreferred, stateStore: MemoryStateStore(), selfID: "self", declaredUTIs: declared)
            .reconcileHandlers(for: config(extensions: ["md"]))
        #expect(b.failedTypes == [preferred])
    }

    @Test func cleanReconcileHasNoStatusMessage() {
        #expect(AppController.handlerStatusMessage(failedTypes: [], unsupported: []) == nil)
    }

    /// A failure must not hide unregisterable extensions, and both must be named.
    @Test func statusMessageReportsFailuresAndUnsupportedTogether() throws {
        let message = try #require(AppController.handlerStatusMessage(failedTypes: ["public.markdown"], unsupported: ["tab", "rout"]))

        #expect(message.contains("1 handler change(s) failed or were denied: public.markdown"))
        #expect(message.contains(".rout, .tab"))
    }

    // MARK: - Restore failure keeps the record (audit 20261111, Reliability)

    @Test func failedRestoreKeepsPriorHandlerRecordForRetry() async {
        let selfID = "com.jsglazer.app-router"
        let registry = MockRegistry(currentUTI: [jsonUTI: selfID])
        registry.failRestores = [jsonUTI]
        let state = MemoryStateStore()
        state.state.utis[jsonUTI] = "com.macromates.textmate"
        let controller = makeController(registry: registry, stateStore: state, selfID: selfID)

        let first = await controller.reconcileHandlers(for: config(extensions: []))

        #expect(first.restored == 0)
        #expect(first.failedTypes == [jsonUTI])
        // Still owned by app-router, so the record must survive: it is the only way back.
        #expect(state.state.utis[jsonUTI] == "com.macromates.textmate")

        // The next pass retries, and a successful restore finally clears the record.
        registry.failRestores = []
        let second = await controller.reconcileHandlers(for: config(extensions: []))
        #expect(second.restored == 1)
        #expect(registry.restoredUTIs.first?.bundle == "com.macromates.textmate")
        #expect(state.state.utis[jsonUTI] == nil)
    }

    @Test func failedSchemeRestoreKeepsRecord() async {
        let selfID = "self"
        let registry = MockRegistry(currentScheme: ["https": selfID])
        registry.failRestores = ["https"]
        let state = MemoryStateStore()
        state.state.schemes["https"] = "com.apple.Safari"
        let controller = makeController(registry: registry, stateStore: state, selfID: selfID)

        let result = await controller.reconcileHandlers(for: config(extensions: [], urls: false))

        #expect(result.failedTypes == ["https"])
        #expect(state.state.schemes["https"] == "com.apple.Safari")
    }

    @Test func recordDroppedWhenAnotherAppAlreadyOwnsTheType() async {
        // The user switched .json to another app themselves: nothing to restore, and app-router no longer owns it, so the record goes.
        let registry = MockRegistry(currentUTI: [jsonUTI: "com.microsoft.VSCode"])
        let state = MemoryStateStore()
        state.state.utis[jsonUTI] = "com.macromates.textmate"
        let controller = makeController(registry: registry, stateStore: state, selfID: "self")

        let result = await controller.reconcileHandlers(for: config(extensions: []))

        #expect(result.failedTypes.isEmpty)
        #expect(registry.restoredUTIs.isEmpty)
        #expect(state.state.utis[jsonUTI] == nil)
    }
}
