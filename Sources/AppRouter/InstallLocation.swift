import AppKit

/// Launch-location guard (Update 1.0.9): app-router becomes the system default handler for
/// many file types and URL schemes, and Launch Services binds those to whichever registered
/// copy it prefers — so a stray build in `dist/`, a dev folder, a Dropbox backup, or an
/// App-Translocated copy opened straight from the DMG could silently take over routing.
/// The GUI therefore only runs from `/Applications` or `~/Applications`.
///
/// A stray copy forwards its launch's open event to the installed copy (`InstallHandoffDelegate`) instead of dropping it.
///
/// Bypass for testing a dev build (either works):
///   open --env APP_ROUTER_ALLOW_ANY_LOCATION=1 dist/app-router.app
///   defaults write com.jsglazer.app-router AllowAnyLocation -bool YES
enum InstallLocation {

    static let bypassEnvironmentKey = "APP_ROUTER_ALLOW_ANY_LOCATION"
    static let bypassDefaultsKey = "AllowAnyLocation"

    /// The folders app-router may run from.
    static func allowedFolders(home: String) -> [String] {
        ["/Applications", (home as NSString).appendingPathComponent("Applications")]
    }

    /// Whether `bundlePath` sits directly inside one of the allowed folders. Symlinks and
    /// `..` are resolved first so a link into a dev folder can't masquerade as installed.
    static func isAllowed(bundlePath: String, home: String) -> Bool {
        let resolved = (bundlePath as NSString).resolvingSymlinksInPath
        let parent = (resolved as NSString).deletingLastPathComponent
        return allowedFolders(home: home).contains {
            ($0 as NSString).resolvingSymlinksInPath == parent
        }
    }

    /// What the GUI launch should do about its location.
    enum Decision: Equatable {
        /// Run normally.
        case run
        /// A copy is installed: forward this launch's open event to it, then exit.
        case handOff(installed: URL)
        /// No installed copy: explain and quit.
        case refuse
    }

    /// Decides the GUI launch's fate. `installedCopyExists` is injectable for tests.
    static func decide(bundlePath: String, bundleIdentifier: String?, home: String, bypass: Bool,
                       installedCopyExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Decision {
        // A bare `swift run` binary has no bundle — that's a developer run, not an install.
        guard bundleIdentifier != nil, bundlePath.hasSuffix(".app"), !bypass else { return .run }
        guard !isAllowed(bundlePath: bundlePath, home: home) else { return .run }
        let name = (bundlePath as NSString).lastPathComponent
        let installed = allowedFolders(home: home)
            .map { ($0 as NSString).appendingPathComponent(name) }
            .first(where: installedCopyExists)
        return installed.map { .handOff(installed: URL(fileURLWithPath: $0)) } ?? .refuse
    }

    /// The decision for this process.
    @MainActor
    static func currentDecision(bundle: Bundle = .main,
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> Decision {
        let bypass = environment[bypassEnvironmentKey] == "1" || UserDefaults.standard.bool(forKey: bypassDefaultsKey)
        let decision = decide(bundlePath: bundle.bundlePath, bundleIdentifier: bundle.bundleIdentifier,
                              home: FileManager.default.homeDirectoryForCurrentUser.path, bypass: bypass)
        if decision != .run { Log.routing.error("refusing to run from \(bundle.bundlePath, privacy: .public)") }
        return decision
    }

    /// No installed copy exists: explain, offer to reveal this copy, and quit.
    @MainActor
    static func refuseAndExit(bundle: Bundle = .main) -> Never {
        let alert = NSAlert()
        alert.messageText = "Move app-router to Applications"
        alert.informativeText = "app-router only runs from the Applications folder, so a stray copy can't take over "
            + "as the default app for your files and links.\n\nThis copy is at:\n\(bundle.bundlePath)\n\n"
            + "Drag app-router into /Applications and open it from there."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Show in Finder")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bundle.bundlePath)])
        }
        exit(1)
    }
}

/// Application delegate for a stray (non-installed) copy that hands off to the installed one (audit 20261111, Reliability).
///
/// The old guard ran before `app.run()`, so it opened the installed app with no URLs and the click that launched the stray copy was lost; it also exited 0 even when the hand-off failed. This delegate lets AppKit deliver the launch's open event first (`application(_:open:)` arrives before `applicationDidFinishLaunching`), forwards those URLs to the installed copy, and shows an alert and exits 1 if the hand-off fails.
@MainActor
final class InstallHandoffDelegate: NSObject, NSApplicationDelegate {
    /// Opens `urls` (possibly none) with the app at `appURL`, then calls back with any error.
    typealias Opener = @MainActor (_ urls: [URL], _ appURL: URL, _ completion: @escaping @Sendable (Error?) -> Void) -> Void

    private let installed: URL
    private let opener: Opener
    private let alert: @MainActor (_ message: String) -> Void
    private let terminate: @MainActor (_ code: Int32) -> Void
    private(set) var pendingURLs: [URL] = []
    private var didHandOff = false

    init(installed: URL,
         opener: @escaping Opener = InstallHandoffDelegate.workspaceOpener,
         alert: @escaping @MainActor (String) -> Void = InstallHandoffDelegate.showAlert,
         terminate: @escaping @MainActor (Int32) -> Void = { exit($0) }) {
        self.installed = installed
        self.opener = opener
        self.alert = alert
        self.terminate = terminate
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if didHandOff { forward(urls) } else { pendingURLs.append(contentsOf: urls) }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        application(sender, open: [URL(fileURLWithPath: filename)])
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didHandOff = true
        let urls = pendingURLs
        pendingURLs = []
        forward(urls)
        // Backstop in case Launch Services never calls back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            Log.routing.error("hand-off to installed copy timed out")
            self?.terminate(0)
        }
    }

    private func forward(_ urls: [URL]) {
        Log.routing.notice("handing off \(urls.count, privacy: .public) item(s) to installed copy at \(self.installed.path, privacy: .public)")
        opener(urls, installed) { [weak self] error in
            Task { @MainActor [weak self] in self?.handOffFinished(error) }
        }
    }

    func handOffFinished(_ error: Error?) {
        if let error {
            Log.routing.error("hand-off to installed copy failed: \(error.localizedDescription, privacy: .public)")
            alert("app-router couldn't hand off to the copy in \(installed.deletingLastPathComponent().path).\n\n\(error.localizedDescription)")
            terminate(1)
        } else {
            terminate(0)
        }
    }

    static func workspaceOpener(_ urls: [URL], _ appURL: URL, _ completion: @escaping @Sendable (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        if urls.isEmpty {
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in completion(error) }
        } else {
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { _, error in completion(error) }
        }
    }

    static func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't open app-router"
        alert.informativeText = message
        alert.alertStyle = .critical
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
