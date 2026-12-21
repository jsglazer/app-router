import AppKit
import UniformTypeIdentifiers
import UserNotifications
import AppRouterCore

/// The GUI shell: wires the pure routing engine to AppKit, hosts the config store +
/// hot-reload, handles incoming open-file / open-URL events, and offers the explicit
/// default-handler registration action.
///
/// It never routes by itself — it asks `RoutingEngine` for a `RouteResolution` and then
/// only *presents* (popup) or *launches* (via `AppLauncher`). All Launch Services access
/// goes through `HandlerRegistry`.
@MainActor
public final class AppController: NSObject, NSApplicationDelegate {

    private let store: ConfigStore
    private let launcher: AppLauncher
    private let registry: HandlerRegistry
    private let stateStore: HandlerStateStore
    private let reconciler: HandlerReconciler
    private let makePopup: SelectionPopupFactory
    private let configURL: URL
    private let startupError: ConfigError?
    /// This app's bundle identifier (injectable for tests, where `Bundle.main` has none).
    private let selfBundleID: String?
    private var reloader: ConfigReloader?
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    /// The popup on screen, if any. Only one is shown at a time (audit 20261111).
    private var activePopup: SelectionPopup?
    /// Multi-target inputs waiting for the current popup to finish. Opening several files at once used to present one popup per file, and each new popup made the previous one resign key, which cancelled it and silently dropped that file.
    private var queuedPopups: [(targets: [TargetConfig], input: String)] = []
    /// True when this process was launched as a *duplicate* while another app-router was
    /// already resident (Update03). Such an instance routes whatever open event it was
    /// launched for, then terminates — it never installs a second menu-bar item.
    private var isTransientInstance = false

    init(
        store: ConfigStore,
        configURL: URL,
        startupError: ConfigError? = nil,
        launcher: AppLauncher = SystemAppLauncher(),
        registry: HandlerRegistry = SystemHandlerRegistry(),
        stateStore: HandlerStateStore? = nil,
        selfBundleID: String? = Bundle.main.bundleIdentifier,
        declaredUTIs: (@MainActor () -> [String])? = nil,
        declaredSchemes: (@MainActor () -> [String])? = nil,
        popupFactory: SelectionPopupFactory? = nil
    ) {
        self.store = store
        self.configURL = configURL
        self.startupError = startupError
        self.launcher = launcher
        self.registry = registry
        self.selfBundleID = selfBundleID
        let stateStore = stateStore
            ?? FileHandlerStateStore(url: FileHandlerStateStore.defaultURL(configPath: configURL.path))
        self.stateStore = stateStore
        // The declared UTIs / schemes are injectable so reconciliation can be unit-tested without a real app bundle (the test bundle's `Bundle.main` declares none).
        self.reconciler = HandlerReconciler(
            registry: registry,
            stateStore: stateStore,
            selfBundleID: selfBundleID,
            declaredUTIs: declaredUTIs ?? { Self.infoPlistUTIs() },
            declaredSchemes: declaredSchemes ?? { Self.infoPlistSchemes() }
        )
        self.makePopup = popupFactory ?? { targets, origin, onSelect in
            PopupPanel(targets: targets, at: origin, onSelect: onSelect)
        }
    }

    // MARK: - Lifecycle

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard (Update03): app-router is a resident menu-bar singleton,
        // but macOS can spawn a *second* copy to deliver an open event — when more than
        // one bundle with this identifier is registered with Launch Services (e.g. a
        // backup copy in Dropbox/iCloud) or the primary copy is App-Translocated out of a
        // quarantined download. A second resident instance leaves a duplicate ⇄ menu-bar
        // icon that never quits. If another instance is already running, treat this launch
        // as transient: skip the status item and hot-reload, route the open event we were
        // launched for, then terminate — leaving the original as the sole handler.
        if hasOtherRunningInstance() {
            isTransientInstance = true
            Log.routing.notice("another app-router instance is running; this launch is transient")
            // Backstop for a bare relaunch that carries no open event: exit once idle.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.finishTransientIfNeeded()
            }
            return
        }
        setupStatusItem()
        startHotReload()
        // Surface a startup config failure once (audit M3): otherwise the menu bar looks
        // normal while every route silently dies against an empty config.
        if let startupError {
            Log.config.error("startup config error: \(startupError.message, privacy: .public)")
            showStatus("Config not loaded: \(startupError.message)", isError: true)
            presentInfo("Config not loaded", body: "app-router started with an empty routing table.\n\n\(startupError.message)")
            return
        }
        // Config-driven registration (Update02): on launch make app-router the default
        // handler for exactly the extensions/schemes the current config uses. Idempotent —
        // types already owned are skipped, so this only prompts for genuinely new types.
        Task { await self.autoReconcileHandlers() }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "⇄"
        let menu = NSMenu()
        let status = NSMenuItem(title: "app-router", action: nil, keyEquivalent: "")
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Reveal Config in Finder", action: #selector(revealConfig), keyEquivalent: "")
        menu.addItem(withTitle: "Validate Config…", action: #selector(validateConfig), keyEquivalent: "")
        menu.addItem(withTitle: "Register as Default Handler…", action: #selector(registerDefaults), keyEquivalent: "")
        menu.addItem(.separator())
        menu.items.forEach { $0.target = self }
        // Quit targets NSApp, not self: AppController doesn't implement terminate(_:), so
        // targeting self left the item permanently disabled (greyed out).
        let quit = menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        // Version line at the bottom of the menu, same source as the chooser popup's footer.
        if let version = PopupPanel.bundleVersion {
            menu.addItem(.separator())
            let versionItem = NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: "")
            versionItem.isEnabled = false
            menu.addItem(versionItem)
        }
        item.menu = menu
        statusItem = item
        statusMenuItem = status
    }

    private func startHotReload() {
        let watcher = FSFileWatcher(url: configURL) { [weak self] health in
            Task { @MainActor in self?.handleWatchHealth(health) }
        }
        let source = FileConfigSource(url: configURL)
        let reloader = ConfigReloader(store: store, source: source, watcher: watcher) { [weak self] result in
            Task { @MainActor in self?.handleReloadResult(result) }
        }
        reloader.begin()
        self.reloader = reloader
    }

    /// Menu-bar warning while the config watcher can't see the file (audit 20261111). Recovery needs no handling here: the watcher reloads the reappeared file, and that reload result resets the status.
    private func handleWatchHealth(_ health: WatchHealth) {
        switch health {
        case .watching:
            break
        case .waitingForFile:
            showStatus("config.jsonc is missing. Waiting for it to reappear; the last loaded config stays active.", isError: true)
        case .failed:
            showStatus("Can't watch the config folder. Retrying; config changes won't apply until then.", isError: true)
        }
    }

    /// Non-blocking reload feedback (audit M2): a rejected reload updates the menu-bar
    /// state and posts a notification instead of seizing the app with a modal `NSAlert`.
    private func handleReloadResult(_ result: ReloadResult) {
        switch result {
        case .applied:
            Log.config.info("config reloaded successfully")
            showStatus(nil, isError: false)
            // Auto-register on save (Update02): reconcile the OS default handlers to the
            // just-applied config — register newly-added extensions, restore the prior
            // handler for any the config no longer references.
            Task { await self.autoReconcileHandlers() }
        case .rejected(let error):
            Log.config.error("reload rejected: \(error.message, privacy: .public)")
            showStatus("Config not reloaded: \(error.message)", isError: true)
            presentInfo("Config not reloaded", body: "The previous configuration is still active.\n\n\(error.message)")
        }
    }

    // MARK: - Incoming open events

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            route(url.isFileURL ? url.path : url.absoluteString)
        }
    }

    public func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        route(filename)
        return true
    }

    /// The single routing path shared by every incoming event.
    private func route(_ raw: String) {
        switch store.currentEngine.resolve(raw) {
        case .none:
            Log.routing.notice("no route for input: \(raw, privacy: .private(mask: .hash))")
            NSSound.beep()
            finishTransientIfNeeded()
        case .fallback(let target, _), .single(let target, _):
            launch(target, input: raw)
            finishTransientIfNeeded()
        case .multiple(let targets, _):
            if activePopup == nil {
                presentPopup(targets: targets, input: raw)
            } else {
                queuedPopups.append((targets, raw))
            }
        }
    }

    private func launch(_ rawTarget: TargetConfig, input: String) {
        // Wildcard expansion (Update04): resolve any glob in the target's path fields to the
        // real bundle on disk *before* the existence check and argv build, so a config like
        // `/Applications/texstudio-*.app` keeps working across version-stamped renames.
        let target = TargetPathExpander.expand(rawTarget)
        // App-not-found error (Update03): surface a mistyped/missing path as a clear
        // message instead of a silent `open` failure. A `system` target has no local path
        // to verify (nil), so it is never blocked here.
        if let path = TargetResolver.primaryExecutablePath(for: target),
           !FileManager.default.fileExists(atPath: path) {
            Log.routing.error("target \"\(target.name, privacy: .public)\" not found at \(path, privacy: .public)")
            showStatus("“\(target.name)” not found at \(path) — check config.jsonc.", isError: true)
            presentInfo("App not found",
                        body: "Can't open with “\(target.name)”.\n\nNothing exists at:\n\(path)\n\nCheck the path in config.jsonc — it may be misspelled.")
            NSSound.beep()
            return
        }

        let routeInput = store.currentEngine.classify(input)
        var systemBundleID: String?
        if target.system == true {
            systemBundleID = recordedSystemHandler(for: routeInput)
            // Loop guard (audit C1): if app-router is itself the current default for this
            // type and we have no recorded prior handler, a bare `open` would dispatch
            // straight back to us forever. Refuse with a visible signal instead.
            if systemBundleID == nil, isSelfDefaultHandler(for: routeInput) {
                Log.routing.error("""
                    refusing system fallback for \(input, privacy: .private(mask: .hash)): \
                    app-router is the default and no previous handler is recorded
                    """)
                showStatus("No prior system handler recorded for this type; not opening to avoid a loop.", isError: true)
                NSSound.beep()
                return
            }
        }

        let argv = TargetResolver.argv(for: target, input: input, systemHandlerBundleID: systemBundleID)
        do {
            try launcher.launch(argv: argv)
            Log.routing.info("launched \"\(target.name, privacy: .public)\" argv: \(argv, privacy: .private(mask: .hash))")
        } catch {
            Log.routing.error("launch failed for \"\(target.name, privacy: .public)\": \(error.localizedDescription, privacy: .public)")
            NSSound.beep()
        }
    }

    private func presentPopup(targets: [TargetConfig], input: String) {
        weak var shown: SelectionPopup?
        let popup = makePopup(targets, NSEvent.mouseLocation) { [weak self] chosen in
            self?.popupFinished(shown, chosen: chosen, input: input)
        }
        shown = popup
        activePopup = popup
        popup.show()
    }

    /// A popup completed. Only the popup that is still active may clear `activePopup` (audit 20261111): a late completion from an earlier popup used to drop the only strong reference to the one on screen. The next queued input is shown on the next run-loop turn, after the finished panel has fully closed.
    private func popupFinished(_ popup: SelectionPopup?, chosen: TargetConfig?, input: String) {
        guard let popup, activePopup === popup else { return }
        activePopup = nil
        if let chosen { launch(chosen, input: input) }
        if queuedPopups.isEmpty {
            finishTransientIfNeeded()
        } else {
            DispatchQueue.main.async { [weak self] in self?.presentNextQueuedPopup() }
        }
    }

    private func presentNextQueuedPopup() {
        guard activePopup == nil, !queuedPopups.isEmpty else { return }
        let next = queuedPopups.removeFirst()
        presentPopup(targets: next.targets, input: next.input)
    }

    // MARK: - Single-instance lifecycle (Update03)

    /// Whether another app-router process (any registered copy, at any path) is already
    /// running. Matching on the bundle identifier catches duplicates launched from a
    /// backup copy or an App-Translocation path, not just the primary in /Applications.
    private func hasOtherRunningInstance() -> Bool {
        guard let selfID = selfBundleID else { return false }
        let current = NSRunningApplication.current
        return NSRunningApplication
            .runningApplications(withBundleIdentifier: selfID)
            .contains { $0 != current }
    }

    /// Terminate a transient instance once it has finished routing (no popup still open).
    /// A no-op for the resident instance and while a selection popup is on screen.
    private func finishTransientIfNeeded() {
        guard isTransientInstance, activePopup == nil, queuedPopups.isEmpty else { return }
        Log.routing.notice("transient app-router instance done; terminating")
        NSApp.terminate(nil)
    }

    // MARK: - C1 system-handler resolution

    /// The bundle id of the handler that owned this input's type *before* app-router
    /// registered itself, recorded at registration time (audit C1).
    private func recordedSystemHandler(for input: RouteInput) -> String? {
        let state = stateStore.load()
        switch input {
        case .url(let urlString):
            guard let scheme = URLScheme.scheme(of: urlString) else { return nil }
            return state.schemes[scheme]
        case .file(_, let ext):
            guard let type = resolvedType(forExtension: ext) else { return nil }
            // Walk up the conformance tree: a type app-router only owns via a supertype
            // (e.g. a .log file caught through public.plain-text) falls back to the handler
            // recorded for that supertype instead of tripping the C1 loop guard.
            if let direct = state.utis[type.identifier] { return direct }
            return type.supertypes.lazy.compactMap { state.utis[$0.identifier] }.first
        }
    }

    /// Whether app-router is currently the registered default handler for this input's
    /// type — the precondition for the C1 loop.
    private func isSelfDefaultHandler(for input: RouteInput) -> Bool {
        guard let selfID = selfBundleID else { return false }
        switch input {
        case .url(let urlString):
            guard let scheme = URLScheme.scheme(of: urlString) else { return false }
            return registry.currentDefaultHandler(forScheme: scheme) == selfID
        case .file(_, let ext):
            guard let type = resolvedType(forExtension: ext) else { return false }
            return registry.currentDefaultHandler(forUTI: type.identifier) == selfID
        }
    }

    private func resolvedType(forExtension ext: String) -> UTType? {
        reconciler.resolvedType(forExtension: ext)
    }

    // MARK: - Menu actions

    @objc private func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configURL])
    }

    /// "Validate Config…" menu action (Update03): re-reads config.jsonc from disk, runs the
    /// full JSONC → decode → schema-validate pipeline, and additionally checks that every
    /// referenced app/exec/browser path exists on disk. Reports the outcome in a modal
    /// alert (a user-initiated action, so blocking is appropriate — unlike hot-reload).
    @objc private func validateConfig() {
        let result = ConfigValidationReport.make(for: configURL)
        presentAlert(title: result.title, body: result.body, style: result.style)
    }

    /// Modal alert for user-initiated actions (Validate Config). Activates the accessory
    /// app first so the alert comes to the front.
    private func presentAlert(title: String, body: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = style
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Manual "Register as Default Handler…" menu action. Now config-driven (Update02): it
    /// reconciles the OS default handlers to the *current* config and reports the result,
    /// including any config extensions that resolve only to an over-broad type.
    @objc private func registerDefaults() {
        Task {
            let result = await reconcileHandlers(for: store.current)
            var summary = "Registered \(result.registered), restored \(result.restored), failed \(result.failed)."
            if !result.unsupported.isEmpty {
                summary += "\n\nNot registerable (no specific file type — only an over-broad one like plain text or data): "
                    + result.unsupported.sorted().map { ".\($0)" }.joined(separator: ", ") + "."
            }
            Log.registration.notice("registration complete — \(summary, privacy: .public)")
            let status = Self.handlerStatusMessage(failedTypes: result.failedTypes, unsupported: result.unsupported)
            showStatus(status, isError: status != nil)
            presentInfo("Default handler registration", body: summary)
        }
    }

    /// Fire-and-forget reconcile used by launch and hot-reload. Silent on a clean pass;
    /// only surfaces the non-blocking menu-bar state when something failed or a config
    /// extension can't be registered — auto-registration must never nag with a modal.
    private func autoReconcileHandlers() async {
        let result = await reconcileHandlers(for: store.current)
        if result.registered > 0 || result.restored > 0 {
            Log.registration.notice("auto-reconcile — registered \(result.registered, privacy: .public), restored \(result.restored, privacy: .public)")
        }
        let status = Self.handlerStatusMessage(failedTypes: result.failedTypes, unsupported: result.unsupported)
        showStatus(status, isError: status != nil)
    }

    /// The menu-bar text for a reconcile, or `nil` when it was clean. Reports failures and
    /// unregisterable extensions together, naming each one: showing only the failure count
    /// hid the fact that a config extension was never declared, which is the actionable part.
    static func handlerStatusMessage(failedTypes: [String], unsupported: [String]) -> String? {
        var parts: [String] = []
        if !failedTypes.isEmpty {
            parts.append("\(failedTypes.count) handler change(s) failed or were denied: "
                + failedTypes.sorted().joined(separator: ", "))
        }
        if !unsupported.isEmpty {
            parts.append("Not registerable (over-broad type): "
                + unsupported.sorted().map { ".\($0)" }.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Config-driven handler reconciliation (Update02)

    /// Reconciles OS default handlers to `config` through the serialized `HandlerReconciler` (see there for the rules).
    @discardableResult
    func reconcileHandlers(for config: RouterConfig) async -> ReconcileResult {
        await reconciler.reconcile(config)
    }

    private static func infoPlistUTIs() -> [String] {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])?
            .compactMap { $0["LSItemContentTypes"] as? [String] }
            .flatMap { $0 } ?? []
    }

    private static func infoPlistSchemes() -> [String] {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])?
            .compactMap { $0["CFBundleURLSchemes"] as? [String] }
            .flatMap { $0 } ?? []
    }

    // MARK: - Non-blocking user feedback

    /// Reflect state in the menu-bar item and its first (info) menu entry. A `nil` message
    /// clears back to the normal, healthy state.
    private func showStatus(_ message: String?, isError: Bool) {
        statusItem?.button?.title = isError ? "⇄⚠︎" : "⇄"
        statusMenuItem?.title = message ?? "app-router"
        statusMenuItem?.toolTip = message
    }

    /// Post a system notification, when possible. `UNUserNotificationCenter` requires a
    /// real app bundle; a bare binary (H1 packaging is deferred) has no bundle identifier
    /// and calling `.current()` would trap — so we degrade to the menu-bar state only.
    private func presentInfo(_ title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            // Re-fetch the singleton here rather than capturing it, to keep this
            // `@Sendable` completion free of non-Sendable captures.
            UNUserNotificationCenter.current()
                .add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
