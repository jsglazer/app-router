import Testing
@testable import AppRouterCore

/// Update009: one `extensions` entry may cover several extensions.
@Suite struct ExtensionKeyGroupsTests {

    private let targets = #"[{ "name": "A", "app": "/A.app" }, { "name": "B", "app": "/B.app" }]"#

    private func load(_ extensions: String) throws -> RouterConfig {
        try ConfigLoader.load(jsonc: "{ \"extensions\": { \(extensions) } }")
    }

    @Test func quotedListAppliesTargetsToEveryExtension() throws {
        let config = try load("\"md\",\"txt\",\"sh\": \(targets), \"pdf\": [{ \"name\": \"P\", \"app\": \"/P.app\" }]")
        #expect(Set(config.extensions.keys) == ["md", "txt", "sh", "pdf"])
        #expect(config.extensions["pdf"]?.map(\.name) == ["P"])

        let engine = RoutingEngine(config: config)
        for file in ["/x/a.md", "/x/a.txt", "/x/a.SH"] {
            #expect(engine.candidates(for: engine.classify(file)).map(\.name) == ["A", "B"])
        }
    }

    @Test func singleCommaSeparatedKeyIsEquivalent() throws {
        #expect(try load("\"md, txt , sh\": \(targets)") == load("\"md\",\"txt\",\"sh\": \(targets)"))
    }

    @Test func listMaySpanLinesAndContainComments() throws {
        let config = try load("\"md\", // notes\n  \"txt\" /* plain */,\n  \"sh\": \(targets)")
        #expect(Set(config.extensions.keys) == ["md", "txt", "sh"])
    }

    @Test func joiningKeepsLineCount() {
        let input = "{\"extensions\":{\"md\",\n\"txt\"\n: []}}"
        #expect(ExtensionKeyGroups.joinKeyLists(input) == "{\"extensions\":{\"md,txt\"\n\n: []}}")
    }

    @Test func ordinaryJSONIsUntouched() {
        let input = #"{ "extensions": { "sh": [{ "name": "a, \"b\"", "exec": "/h", "args": ["x", "y"] }] }, "urls": [{ "match": "a,b" }] }"#
        #expect(ExtensionKeyGroups.joinKeyLists(input) == input)
    }

    @Test func keyListOutsideExtensionsIsStillAnError() {
        #expect(throws: ConfigError.self) {
            try ConfigLoader.load(jsonc: #"{ "default": { "name","app": "/A.app" } }"#)
        }
        #expect(throws: ConfigError.self) {
            try ConfigLoader.load(jsonc: #"{ "extensions": { "md": [{ "name": "A", "app","exec": "/A" }] } }"#)
        }
    }

    @Test func duplicateExtensionIsRejected() {
        #expect(throws: ConfigError("extension \"md\" is listed more than once")) {
            try load("\"md\",\"txt\": \(targets), \"md\": \(targets)")
        }
        #expect(throws: ConfigError.self) { try load("\"md\",\"md\": \(targets)") }
    }

    // Real configs list both "R" and "r"; they must keep loading, and the lowercase entry must always win.
    @Test func caseVariantsLoadAndLowercaseWins() throws {
        for _ in 0..<20 {
            let config = try load("\"R\": [{ \"name\": \"Upper\", \"app\": \"/U.app\" }], \"r\",\"rdata\": \(targets)")
            let engine = RoutingEngine(config: config)
            #expect(engine.candidates(for: engine.classify("/x/a.R")).map(\.name) == ["A", "B"])
        }
    }

    @Test func emptyMemberIsRejected() {
        #expect(throws: ConfigError.self) { try load("\"md\",\"\": \(targets)") }
        #expect(throws: ConfigError.self) { try load("\"md,,txt\": \(targets)") }
    }

    @Test func malformedListsFailWithoutCrashing() {
        for bad in ["\"md\",\"txt\"", "\"md\",\"txt\",: []", "\"md\",\"tx", "\"md\\", "\"md\",: []"] {
            #expect(throws: ConfigError.self) { try load(bad) }
        }
    }
}
