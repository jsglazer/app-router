import Foundation
import UniformTypeIdentifiers
import AppRouterCore

/// Outcome of one reconcile pass.
struct ReconcileResult: Equatable, Sendable {
    var registered = 0
    var restored = 0
    var failedTypes: [String] = []
    var unsupported: [String] = []
    var failed: Int { failedTypes.count }
}

/// Config-driven default-handler reconciliation (audit H2/C1, Update02), moved out of `AppController` (audit 20261111, Architecture).
///
/// **Serialized** (audit 20261111, Concurrency): each pass suspends at every Launch Services call while macOS shows its approval prompt. Launch, every applied hot-reload and the Register… menu action can all request a pass, and two overlapping passes each saved their own stale snapshot of `handler-state.json`, so one could erase prior-handler records the other had just captured. Now only one pass runs at a time. Requests that arrive while it runs are coalesced into a single follow-up pass with the newest config, and every waiting caller gets that follow-up's result.
@MainActor
final class HandlerReconciler {

    private let registry: HandlerRegistry
    private let stateStore: HandlerStateStore
    private let selfBundleID: String?
    private let declaredUTIsProvider: @MainActor () -> [String]
    private let declaredSchemesProvider: @MainActor () -> [String]

    private var isRunning = false
    private var pendingConfig: RouterConfig?
    private var pendingWaiters: [CheckedContinuation<ReconcileResult, Never>] = []

    /// How many callers are waiting for the coalesced follow-up pass (for tests).
    var queuedRequestCount: Int { pendingWaiters.count }

    init(
        registry: HandlerRegistry,
        stateStore: HandlerStateStore,
        selfBundleID: String?,
        declaredUTIs: @escaping @MainActor () -> [String],
        declaredSchemes: @escaping @MainActor () -> [String]
    ) {
        self.registry = registry
        self.stateStore = stateStore
        self.selfBundleID = selfBundleID
        self.declaredUTIsProvider = declaredUTIs
        self.declaredSchemesProvider = declaredSchemes
    }

    // MARK: - Serialization

    /// Reconciles OS default handlers to `config`, never overlapping another pass.
    func reconcile(_ config: RouterConfig) async -> ReconcileResult {
        if isRunning {
            // Coalesce: the newest config wins, and all waiters share the follow-up result.
            pendingConfig = config
            return await withCheckedContinuation { pendingWaiters.append($0) }
        }
        isRunning = true
        defer { isRunning = false }
        let result = await performPass(config)
        while let next = pendingConfig {
            pendingConfig = nil
            let waiters = pendingWaiters
            pendingWaiters = []
            let followUp = await performPass(next)
            waiters.forEach { $0.resume(returning: followUp) }
        }
        return result
    }

    // MARK: - One pass

    /// Registers the extensions/schemes the config uses (recording each prior handler so the C1 fallback can dispatch back to it), and restores the prior handler for any type app-router owns that the config no longer references. Skips types already pointing at app-router.
    private func performPass(_ config: RouterConfig) async -> ReconcileResult {
        // Loaded inside the serialized pass, so it always reflects the previous pass's save.
        var state = stateStore.load()
        let desired = desiredUTIs(for: config)
        let wantSchemes = desiredSchemes(for: config)
        var result = ReconcileResult(unsupported: desired.unsupported)

        for uti in desired.utis {
            await claim(uti, kind: .uti, isPrimary: desired.primary.contains(uti), state: &state, result: &result)
        }
        for (uti, previous) in state.utis where !desired.utis.contains(uti) {
            await relinquish(uti, kind: .uti, previous: previous, state: &state, result: &result)
        }
        for scheme in wantSchemes {
            await claim(scheme, kind: .scheme, isPrimary: true, state: &state, result: &result)
        }
        for (scheme, previous) in state.schemes where !wantSchemes.contains(scheme) {
            await relinquish(scheme, kind: .scheme, previous: previous, state: &state, result: &result)
        }

        stateStore.save(state)
        return result
    }

    private enum Kind: String { case uti = "UTI", scheme }

    private func currentHandler(_ key: String, _ kind: Kind) -> String? {
        kind == .uti ? registry.currentDefaultHandler(forUTI: key) : registry.currentDefaultHandler(forScheme: key)
    }

    /// Takes over one desired type unless app-router already owns it.
    private func claim(_ key: String, kind: Kind, isPrimary: Bool, state: inout HandlerState, result: inout ReconcileResult) async {
        let current = currentHandler(key, kind)
        if current == selfBundleID { return }
        if let current {
            if kind == .uti { state.recordUTI(key, previous: current) } else { state.recordScheme(key, previous: current) }
        }
        do {
            if kind == .uti { try await registry.setDefaultHandler(forUTI: key) } else { try await registry.setDefaultHandler(forScheme: key) }
            result.registered += 1
        } catch where isPrimary {
            result.failedTypes.append(key)
            Log.registration.error("\(kind.rawValue, privacy: .public) \(key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        } catch {
            // A secondary type (e.g. public.markdown where .md files resolve to net.daringfireball.markdown): this extension's files still route, so there is nothing for the user to act on.
            Log.registration.notice("secondary UTI \(key, privacy: .public) not claimed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Hands one no-longer-referenced type back to its prior handler. The record is dropped only once app-router no longer owns the type (audit 20261111, Reliability): after a successful restore, or when another app already took it over. A failed or denied restore keeps the record so the next pass retries, and so the C1 fallback can still reach the prior handler meanwhile.
    private func relinquish(_ key: String, kind: Kind, previous: String, state: inout HandlerState, result: inout ReconcileResult) async {
        if currentHandler(key, kind) == selfBundleID {
            do {
                if kind == .uti {
                    try await registry.restoreDefaultHandler(forUTI: key, toBundleID: previous)
                } else {
                    try await registry.restoreDefaultHandler(forScheme: key, toBundleID: previous)
                }
                result.restored += 1
            } catch {
                result.failedTypes.append(key)
                let reason = error.localizedDescription
                Log.registration.error("""
                    restore \(kind.rawValue, privacy: .public) \(key, privacy: .public) → \(previous, privacy: .public) \
                    failed, keeping the record to retry: \(reason, privacy: .public)
                    """)
                return
            }
        }
        if kind == .uti { state.utis[key] = nil } else { state.schemes[key] = nil }
    }

    // MARK: - Desired types

    /// UTIs app-router must never claim, even if a config extension resolves to one. These supertypes match huge swaths of files; registering them is exactly what made app-router the handler for every text file (including its own config.jsonc) and fed the focus-stealing routing loop. `public.plain-text` is deliberately NOT listed: it is the concrete type of `.txt`, claimed only when the config routes `txt`. Files that reach app-router through it (e.g. `.log`) fall back to its recorded prior handler (see `AppController.recordedSystemHandler`).
    static let overBroadUTIs: Set<String> = [
        "public.item", "public.content", "public.composite-content",
        "public.data", "public.text",
        "public.source-code", "public.script", "public.executable"
    ]

    struct DesiredUTIs {
        var utis: Set<String> = []
        /// Each extension's first owned type, the system's preferred one: only failing to claim one of these means an extension won't route.
        var primary: Set<String> = []
        /// Config extensions that resolve to no UTI or only an over-broad supertype.
        var unsupported: [String] = []
    }

    /// The UTIs app-router should own for `config`: each config extension resolved through `ownedUTIs`. Info.plist declares a catch-all `public.data` document type with `LSHandlerRank` None (Update007), so Launch Services accepts app-router as the default for any concrete or dynamic (`dyn.*`) type.
    func desiredUTIs(for config: RouterConfig) -> DesiredUTIs {
        let declared = Set(declaredUTIsProvider())
        var desired = DesiredUTIs()
        // A Set because config keys are case-sensitive but extensions aren't: "R" and "r" are one extension and must be reported once.
        var unsupported = Set<String>()
        for ext in config.extensions.keys {
            let key = ext.lowercased()
            let owned = Self.ownedUTIs(candidates: Self.candidateTypes(forExtension: key).map(\.identifier), declared: declared)
            guard let first = owned.first else {
                unsupported.insert(key)
                continue
            }
            desired.primary.insert(first)
            desired.utis.formUnion(owned)
        }
        desired.unsupported = unsupported.sorted()
        return desired
    }

    /// Which of an extension's candidate UTIs (system-preferred first) app-router claims: the system-preferred type, declared or not, plus any other candidate Info.plist declares explicitly. Undeclared alternates are not: an extension can share a secondary type with unrelated files (e.g. `.ts` is also an MPEG-2 transport stream). Over-broad supertypes are never claimed.
    static func ownedUTIs(candidates: [String], declared: Set<String>) -> [String] {
        candidates.enumerated()
            .filter { $0.offset == 0 || declared.contains($0.element) }
            .map(\.element)
            .filter { !overBroadUTIs.contains($0) }
    }

    /// The declared URL schemes, but only when the config actually has URL rules to route. With no `urls`, app-router does not claim the browser role.
    func desiredSchemes(for config: RouterConfig) -> Set<String> {
        config.urls.isEmpty ? [] : Set(declaredSchemesProvider())
    }

    /// The UTI app-router treats an extension as. More than one type can claim the same extension (e.g. `.tex` is both `org.tug.tex` and TeXShop's `edu.uo.texshop.tex`), and which one `UTType(filenameExtension:)` returns depends on the apps installed. Preferring a candidate app-router declares in Info.plist gives the same answer on every Mac; otherwise the system's pick is used.
    func resolvedType(forExtension ext: String) -> UTType? {
        let key = ext.lowercased()
        guard !key.isEmpty else { return nil }
        let declared = Set(declaredUTIsProvider())
        let candidates = Self.candidateTypes(forExtension: key)
        return candidates.first { declared.contains($0.identifier) } ?? candidates.first
    }

    /// Every type registered for `ext`, the system's preferred one first, without duplicates.
    static func candidateTypes(forExtension ext: String) -> [UTType] {
        var result: [UTType] = []
        if let preferred = UTType(filenameExtension: ext) { result.append(preferred) }
        for type in UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil) where !result.contains(type) {
            result.append(type)
        }
        return result
    }
}
