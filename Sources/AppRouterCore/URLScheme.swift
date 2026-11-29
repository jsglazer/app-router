import Foundation

/// The single URL-scheme parser shared by the core and the shell (audit 20261111, Maintainability). Before this, `RoutingEngine.hasURLScheme` required an RFC 3986 scheme while the shell's `AppController.scheme(of:)` accepted any prefix before `://`; they only agreed because classification ran first. One helper removes that drift.
public enum URLScheme {

    /// The lowercased scheme of `raw` when it begins with an RFC 3986 scheme (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`) followed by `://`, otherwise `nil`. File paths never match: they contain no `://`, and a leading `/`, `~` or `-` is not a letter.
    public static func scheme(of raw: String) -> String? {
        guard let colonSlashSlash = raw.range(of: "://") else { return nil }
        let scheme = raw[raw.startIndex..<colonSlashSlash.lowerBound]
        guard let first = scheme.first, first.isASCII, first.isLetter else { return nil }
        let valid = scheme.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "+" || char == "-" || char == ".")
        }
        return valid ? scheme.lowercased() : nil
    }
}
