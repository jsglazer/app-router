import Testing
@testable import AppRouterCore

/// The shared scheme parser (audit 20261111, Maintainability): the core's classification and the shell's scheme lookup must agree by construction.
@Suite struct URLSchemeTests {

    @Test func extractsLowercasedRFCSchemes() {
        #expect(URLScheme.scheme(of: "https://example.com") == "https")
        #expect(URLScheme.scheme(of: "HTTP://EXAMPLE.COM") == "http")
        #expect(URLScheme.scheme(of: "x-man-page://ls") == "x-man-page")
        #expect(URLScheme.scheme(of: "coap+tcp://host") == "coap+tcp")
        #expect(URLScheme.scheme(of: "obsidian://open?vault=a") == "obsidian")
    }

    @Test func rejectsNonSchemePrefixes() {
        // These all contain "://" but the prefix is not an RFC 3986 scheme. The shell's old parser accepted every one of them.
        #expect(URLScheme.scheme(of: "/tmp/a://b.md") == nil)
        #expect(URLScheme.scheme(of: "://example.com") == nil)
        #expect(URLScheme.scheme(of: "1http://example.com") == nil)
        #expect(URLScheme.scheme(of: "-x://example.com") == nil)
        #expect(URLScheme.scheme(of: "ht tp://example.com") == nil)
        #expect(URLScheme.scheme(of: "/Users/me/notes.md") == nil)
    }

    @Test func classificationAgreesWithSchemeParsing() {
        let inputs = ["https://a.b", "/tmp/a://b.md", "1x://y", "mailto:me@example.com", "~/file.txt", "Obsidian://x"]
        for input in inputs {
            #expect(RoutingEngine.hasURLScheme(input) == (URLScheme.scheme(of: input) != nil), "disagreement for \(input)")
        }
    }
}
