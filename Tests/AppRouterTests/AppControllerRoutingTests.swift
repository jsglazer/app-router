import AppKit
import Foundation
import Testing
@testable import AppRouter
@testable import AppRouterCore

/// Records every argv it is asked to launch.
private final class RecordingLauncher: AppLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var _launched: [[String]] = []
    var launched: [[String]] { lock.withLock { _launched } }
    func launch(argv: [String]) throws { lock.withLock { _launched.append(argv) } }
}

private final class NoopRegistry: HandlerRegistry, @unchecked Sendable {
    func currentDefaultHandler(forUTI uti: String) -> String? { nil }
    func currentDefaultHandler(forScheme scheme: String) -> String? { nil }
    func setDefaultHandler(forUTI uti: String) async throws {}
    func setDefaultHandler(forScheme scheme: String) async throws {}
    func restoreDefaultHandler(forUTI uti: String, toBundleID bundleID: String) async throws {}
    func restoreDefaultHandler(forScheme scheme: String, toBundleID bundleID: String) async throws {}
}

private final class NoopStateStore: HandlerStateStore, @unchecked Sendable {
    func load() -> HandlerState { HandlerState() }
    func save(_ state: HandlerState) {}
}

/// A popup the test finishes by hand.
@MainActor
private final class FakePopup: SelectionPopup {
    let targets: [TargetConfig]
    let onSelect: (TargetConfig?) -> Void
    var shown = false
    init(targets: [TargetConfig], onSelect: @escaping (TargetConfig?) -> Void) {
        self.targets = targets
        self.onSelect = onSelect
    }
    func show() { shown = true }
}

/// Multi-item opens (audit 20261111, Reliability): one popup at a time, queued inputs are not dropped, and a stale completion can't clear the popup on screen.
@MainActor
@Suite struct AppControllerRoutingTests {

    // Any existing path passes the app-not-found check; the mock launcher never runs it.
    private let targetA = TargetConfig(name: "A", app: "/tmp")
    private let targetB = TargetConfig(name: "B", app: "/private/tmp")

    private final class Harness {
        var popups: [FakePopup] = []
        let launcher = RecordingLauncher()
        var controller: AppController!
    }

    private func makeHarness() -> Harness {
        let harness = Harness()
        let config = RouterConfig(extensions: ["md": [targetA, targetB], "txt": [targetA]])
        harness.controller = AppController(
            store: ConfigStore(initial: config),
            configURL: URL(fileURLWithPath: "/tmp/app-router-test/config.jsonc"),
            launcher: harness.launcher,
            registry: NoopRegistry(),
            stateStore: NoopStateStore(),
            selfBundleID: "self",
            declaredUTIs: { [] },
            declaredSchemes: { [] },
            popupFactory: { targets, _, onSelect in
                let popup = FakePopup(targets: targets, onSelect: onSelect)
                harness.popups.append(popup)
                return popup
            }
        )
        return harness
    }

    private func open(_ paths: [String], in harness: Harness) {
        harness.controller.application(NSApplication.shared, open: paths.map { URL(fileURLWithPath: $0) })
    }

    /// Lets the controller's `DispatchQueue.main.async` hop run.
    private func drainMainQueue() async throws {
        try await Task.sleep(for: .milliseconds(30))
    }

    @Test func multiOpenShowsOnePopupAtATimeAndKeepsEveryItem() async throws {
        let harness = makeHarness()

        open(["/tmp/one.md", "/tmp/two.md"], in: harness)

        // Only the first popup is on screen; the second item waits instead of cancelling it.
        #expect(harness.popups.count == 1)
        #expect(harness.popups[0].shown)

        harness.popups[0].onSelect(targetA)
        try await drainMainQueue()
        #expect(harness.popups.count == 2)
        #expect(harness.popups[1].shown)

        harness.popups[1].onSelect(targetB)
        try await drainMainQueue()
        #expect(harness.launcher.launched.count == 2)
        #expect(harness.launcher.launched[0].last == "/tmp/one.md")
        #expect(harness.launcher.launched[1].last == "/tmp/two.md")
        #expect(harness.launcher.launched[1].contains("/private/tmp"))
    }

    @Test func cancelledPopupStillAdvancesTheQueue() async throws {
        let harness = makeHarness()
        open(["/tmp/one.md", "/tmp/two.md"], in: harness)

        harness.popups[0].onSelect(nil)
        try await drainMainQueue()

        #expect(harness.launcher.launched.isEmpty)
        #expect(harness.popups.count == 2)
    }

    @Test func staleCompletionDoesNotClearTheVisiblePopup() async throws {
        let harness = makeHarness()
        open(["/tmp/one.md", "/tmp/two.md"], in: harness)
        harness.popups[0].onSelect(targetA)
        try await drainMainQueue()
        #expect(harness.popups.count == 2)

        // A late, duplicate completion from the first popup must be ignored…
        harness.popups[0].onSelect(targetA)
        #expect(harness.launcher.launched.count == 1)

        // …so the second popup is still the active one: a new multi-target open queues behind it instead of replacing it.
        open(["/tmp/three.md"], in: harness)
        try await drainMainQueue()
        #expect(harness.popups.count == 2)
    }

    @Test func singleTargetOpensLaunchWhilePopupIsUp() {
        let harness = makeHarness()
        open(["/tmp/one.md", "/tmp/notes.txt"], in: harness)

        #expect(harness.popups.count == 1)
        #expect(harness.launcher.launched.map { $0.last } == ["/tmp/notes.txt"])
    }

    // MARK: - Log privacy (audit 20261111, Security)

    /// Logger privacy can't be observed at runtime, so this guards the source: routed inputs (URLs may carry OAuth codes or reset tokens) and argv must never be logged `.public`.
    @Test func routedInputsAreNeverLoggedPublicly() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AppRouter/AppController.swift")
        let lines = try String(contentsOf: source, encoding: .utf8).split(separator: "\n")
        let routedValues = ["raw", "input", "argv", "urlString"]
        for line in lines where line.contains("Log.") {
            for value in routedValues {
                #expect(!line.contains("\\(\(value), privacy: .public)"), "routed value `\(value)` logged publicly: \(line)")
            }
        }
        #expect(lines.filter { $0.contains("privacy: .private(mask: .hash)") }.count >= 3)
    }
}
