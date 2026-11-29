import AppKit
import AppRouterCore

// Entry point. Parsing argv yields exactly one of three outcomes (audit H3):
//   .cli   → run the headless harness and exit, never touching AppKit.
//   .error → print usage to stderr and exit 64 (EX_USAGE); a typo'd flag must NOT fall
//            through to launching the GUI.
//   .gui   → launch the menu-bar helper (honoring an optional --config override, L3).

let arguments = Array(CommandLine.arguments.dropFirst())

let guiConfigPath: String?
switch CLIInvocation.parse(arguments) {
case .cli(let invocation):
    exit(CLI.run(invocation, defaultConfigPath: ConfigBootstrap.defaultPath))
case .error(let message):
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(64) // EX_USAGE
case .gui(let configPath):
    guiConfigPath = configPath
}

let configPath = guiConfigPath ?? ConfigBootstrap.defaultPath
let bootstrap = ConfigBootstrap.makeStore(path: configPath)

let app = NSApplication.shared
// Only run from /Applications or ~/Applications — decided before any handler registration
// or open-event delivery, so a dev/dist/backup copy can never become the active router. A
// stray copy with an installed sibling gets a hand-off delegate that forwards the open
// event it was launched for (audit 20261111) instead of the routing controller.
// NSApplication.delegate is weak, so the chosen delegate is kept alive here.
let delegate: NSApplicationDelegate
switch InstallLocation.currentDecision() {
case .run:
    delegate = AppController(
        store: bootstrap.store,
        configURL: URL(fileURLWithPath: configPath),
        startupError: bootstrap.loadError
    )
case .handOff(let installed):
    delegate = InstallHandoffDelegate(installed: installed)
case .refuse:
    InstallLocation.refuseAndExit()
}
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu-bar helper, no Dock icon
app.run()
