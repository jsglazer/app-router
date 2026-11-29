import AppKit
import Foundation
import Testing
@testable import AppRouter

/// The launch-location guard (1.0.9): only /Applications and ~/Applications are allowed.
@Suite struct InstallLocationTests {
    private let home = "/Users/tester"

    @Test func allowsSystemApplications() {
        #expect(InstallLocation.isAllowed(bundlePath: "/Applications/app-router.app", home: home))
    }

    @Test func allowsUserApplications() {
        #expect(InstallLocation.isAllowed(bundlePath: "/Users/tester/Applications/app-router.app", home: home))
    }

    @Test func refusesDistAndDevFolders() {
        #expect(!InstallLocation.isAllowed(bundlePath: "/Users/tester/Dev/2-Projects/Apps/app-router/dist/app-router.app", home: home))
        #expect(!InstallLocation.isAllowed(bundlePath: "/Users/tester/Dropbox/Backup/app-router.app", home: home))
    }

    @Test func refusesNestedSubfolderOfApplications() {
        #expect(!InstallLocation.isAllowed(bundlePath: "/Applications/Old/app-router.app", home: home))
    }

    @Test func refusesAppTranslocation() {
        #expect(!InstallLocation.isAllowed(bundlePath: "/private/var/folders/xy/abc/T/AppTranslocation/1234/d/app-router.app", home: home))
    }

    @Test func refusesDotDotEscape() {
        #expect(!InstallLocation.isAllowed(bundlePath: "/Applications/../Users/tester/Dev/app-router.app", home: home))
    }
}

/// The hand-off from a stray copy to the installed one (audit 20261111, Reliability): the launch's open event is forwarded, and a failed hand-off is reported instead of exiting 0.
@MainActor
@Suite struct InstallHandoffTests {
    private let home = "/Users/tester"
    private let stray = "/Users/tester/Dropbox/Backup/app-router.app"
    private let installed = URL(fileURLWithPath: "/Applications/app-router.app")

    @Test func decidesHandOffWhenAnInstalledCopyExists() {
        let decision = InstallLocation.decide(bundlePath: stray, bundleIdentifier: "id", home: home, bypass: false,
                                              installedCopyExists: { $0 == "/Applications/app-router.app" })
        #expect(decision == .handOff(installed: installed))
    }

    @Test func decidesRefuseWithoutAnInstalledCopy() {
        #expect(InstallLocation.decide(bundlePath: stray, bundleIdentifier: "id", home: home, bypass: false,
                                       installedCopyExists: { _ in false }) == .refuse)
    }

    @Test func runsWhenAllowedBypassedOrBare() {
        #expect(InstallLocation.decide(bundlePath: "/Applications/app-router.app", bundleIdentifier: "id", home: home, bypass: false) == .run)
        #expect(InstallLocation.decide(bundlePath: stray, bundleIdentifier: "id", home: home, bypass: true) == .run)
        #expect(InstallLocation.decide(bundlePath: "/usr/local/bin/app-router", bundleIdentifier: nil, home: home, bypass: false) == .run)
    }

    private final class Calls {
        var opened: [(urls: [URL], app: URL)] = []
        var alerts: [String] = []
        var exitCodes: [Int32] = []
    }

    private func makeDelegate(calls: Calls, failWith error: Error? = nil) -> InstallHandoffDelegate {
        InstallHandoffDelegate(
            installed: installed,
            opener: { urls, app, completion in
                calls.opened.append((urls, app))
                completion(error)
            },
            alert: { calls.alerts.append($0) },
            terminate: { calls.exitCodes.append($0) }
        )
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    @Test func forwardsTheLaunchOpenEventToTheInstalledCopy() async throws {
        let calls = Calls()
        let delegate = makeDelegate(calls: calls)
        let file = URL(fileURLWithPath: "/tmp/notes.md")
        let link = URL(string: "https://example.com/login?code=1")!

        // AppKit delivers the launch's open event before didFinishLaunching.
        delegate.application(NSApplication.shared, open: [file])
        _ = delegate.application(NSApplication.shared, openFile: "/tmp/other.md")
        delegate.application(NSApplication.shared, open: [link])
        #expect(calls.opened.isEmpty)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        try await settle()

        #expect(calls.opened.count == 1)
        #expect(calls.opened.first?.urls == [file, URL(fileURLWithPath: "/tmp/other.md"), link])
        #expect(calls.opened.first?.app == installed)
        #expect(calls.exitCodes == [0])
        #expect(calls.alerts.isEmpty)
    }

    @Test func failedHandOffAlertsAndExitsNonZero() async throws {
        let calls = Calls()
        let delegate = makeDelegate(calls: calls, failWith: CocoaError(.fileNoSuchFile))

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        try await settle()

        #expect(calls.opened.first?.urls.isEmpty == true)
        #expect(calls.alerts.count == 1)
        #expect(calls.exitCodes == [1])
    }
}
