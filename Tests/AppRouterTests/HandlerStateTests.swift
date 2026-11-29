import Foundation
import Testing
@testable import AppRouter

/// The C1 sidecar state that lets `system: true` dispatch to the previous handler.
@Suite struct HandlerStateTests {

    @Test func recordIsFirstWriteWins() {
        var state = HandlerState()
        state.recordScheme("https", previous: "com.apple.Safari")
        state.recordScheme("https", previous: "com.jsglazer.app-router") // must NOT clobber
        state.recordUTI("net.daringfireball.markdown", previous: "com.macromates.textmate")
        state.recordUTI("net.daringfireball.markdown", previous: "com.jsglazer.app-router")

        #expect(state.schemes["https"] == "com.apple.Safari")
        #expect(state.utis["net.daringfireball.markdown"] == "com.macromates.textmate")
    }

    @Test func fileStoreRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-router-test-\(UUID().uuidString)")
            .appendingPathComponent("handler-state.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FileHandlerStateStore(url: url)
        var state = HandlerState()
        state.recordScheme("http", previous: "com.apple.Safari")
        store.save(state)

        let reloaded = FileHandlerStateStore(url: url).load()
        #expect(reloaded == state)
    }

    @Test func missingFileLoadsEmpty() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString).json")
        #expect(FileHandlerStateStore(url: url).load() == HandlerState())
    }

    // MARK: - Durability (audit 20261111, Reliability)

    private func tempStateURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("app-router-test-\(UUID().uuidString)")
            .appendingPathComponent("handler-state.json")
    }

    @Test func saveWritesMainFileAndBackup() throws {
        let url = tempStateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileHandlerStateStore(url: url)
        store.save(HandlerState(schemes: ["https": "com.apple.Safari"]))

        let backup = try Data(contentsOf: store.backupURL)
        #expect(try Data(contentsOf: url) == backup)
    }

    @Test func corruptFileFallsBackToBackupAndIsPreserved() throws {
        let url = tempStateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileHandlerStateStore(url: url)
        let good = HandlerState(utis: ["public.json": "com.macromates.textmate"])
        store.save(good)
        // Simulate a truncated write of the main file.
        try Data("{\"schemes\": {\"ht".utf8).write(to: url)

        #expect(store.load() == good)
        // The bad copy is kept for inspection instead of being silently discarded.
        let preserved = try String(contentsOf: store.corruptURL, encoding: .utf8)
        #expect(preserved.hasPrefix("{\"schemes\""))
    }

    @Test func corruptFileWithoutBackupLoadsEmpty() throws {
        let url = tempStateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = FileHandlerStateStore(url: url)

        #expect(store.load() == HandlerState())
        #expect(FileManager.default.fileExists(atPath: store.corruptURL.path))
    }
}
