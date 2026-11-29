import Foundation
import Testing
@testable import AppRouter

/// Thread-safe recorder for the watcher's callbacks, which arrive on its private queue.
private final class WatchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _changes = 0
    private var _health: [WatchHealth] = []
    var changes: Int { lock.withLock { _changes } }
    var health: [WatchHealth] { lock.withLock { _health } }
    func changed() { lock.withLock { _changes += 1 } }
    func record(_ health: WatchHealth) { lock.withLock { _health.append(health) } }
}

/// Integration tests against the real filesystem (audit 20261111, Test Coverage / Reliability). Intervals are shortened so the give-up path is reached quickly.
@Suite(.serialized) struct FSFileWatcherTests {

    private struct Fixture {
        let folder: URL
        let file: URL
        let log = WatchLog()
        let watcher: FSFileWatcher

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-router-watch-\(UUID().uuidString)")
            file = folder.appendingPathComponent("config.jsonc")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
            let log = self.log
            watcher = FSFileWatcher(
                url: file,
                debounceInterval: .milliseconds(30),
                rearmRetryDelay: .milliseconds(20),
                maxRearmRetries: 2,
                initialPollDelay: 0.05,
                maxPollDelay: 0.2,
                onHealthChange: { log.record($0) }
            )
            watcher.start { log.changed() }
        }

        func cleanUp() {
            watcher.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func waitUntil(timeout: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func detectsAtomicSave() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await waitUntil { fixture.log.health == [.watching] }

        // Editor-style atomic save: write a temp file, rename it over the target.
        let temp = fixture.folder.appendingPathComponent(".config.jsonc.tmp")
        try Data("{\"default\": null}".utf8).write(to: temp)
        _ = try FileManager.default.replaceItemAt(fixture.file, withItemAt: temp)

        try await waitUntil { fixture.log.changes >= 1 }
        // Still watching afterwards: a later in-place write is seen too.
        let before = fixture.log.changes
        try Data("{ }".utf8).write(to: fixture.file)
        try await waitUntil { fixture.log.changes > before }
    }

    @Test func survivesSlowDeleteAndRecreate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await waitUntil { fixture.log.health == [.watching] }

        try FileManager.default.removeItem(at: fixture.file)
        // Gone for far longer than the re-arm retries (2 × 20 ms): the old watcher gave up here for good.
        try await waitUntil { fixture.log.health.last == .waitingForFile }
        try await Task.sleep(for: .milliseconds(300))

        let before = fixture.log.changes
        try Data("{}".utf8).write(to: fixture.file)
        try await waitUntil { fixture.log.health.last == .watching }
        try await waitUntil { fixture.log.changes > before }

        // Re-armed on the new file: later edits still arrive.
        let afterRecreate = fixture.log.changes
        try Data("{ }".utf8).write(to: fixture.file)
        try await waitUntil { fixture.log.changes > afterRecreate }
    }

    @Test func reportsFailureWhenFolderVanishesAndRecovers() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await waitUntil { fixture.log.health == [.watching] }

        try FileManager.default.removeItem(at: fixture.folder)
        try await waitUntil { fixture.log.health.last == .failed }

        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: fixture.file)
        try await waitUntil { fixture.log.health.last == .watching }
    }
}
