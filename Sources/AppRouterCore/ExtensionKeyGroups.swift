import Foundation

/// Lets one `extensions` entry cover several file extensions (Update009). Two spellings are accepted:
///
/// - `"md","txt","sh": [ … ]` — a list of quoted extensions. This is not legal JSON, so `joinKeyLists` rewrites it to the second form before decoding.
/// - `"md, txt, sh": [ … ]` — one comma-separated key, which is legal JSON and is also safe in editors that validate JSONC.
///
/// Either way `expand` turns the entry into one per extension, so the routing engine and the default-handler reconciler only ever see single extensions.
enum ExtensionKeyGroups {

    private struct Container {
        let isObject: Bool
        let isExtensions: Bool
    }

    /// Rewrites `"a","b": …` to `"a,b": …` inside the top-level `extensions` object only. Anywhere else a key list stays a syntax error. Expects comment-free input; whitespace is kept so line numbers don't shift.
    static func joinKeyLists(_ json: String) -> String {
        let scalars = Array(json.unicodeScalars)
        var out = String.UnicodeScalarView()
        var stack: [Container] = []
        var expectsKey = false
        var lastKey = ""
        var i = 0

        while i < scalars.count {
            let c = scalars[i]
            if c == "\"" {
                let end = stringEnd(scalars, from: i)
                if expectsKey {
                    if stack.last?.isExtensions == true {
                        let list = keyList(scalars, from: i)
                        out.append(contentsOf: list.scalars)
                        i = list.end
                        expectsKey = false
                        continue
                    }
                    lastKey = string(scalars[i..<end])
                    expectsKey = false
                }
                out.append(contentsOf: scalars[i..<end])
                i = end
                continue
            }

            switch c {
            case "{":
                stack.append(Container(isObject: true, isExtensions: stack.count == 1 && lastKey == "\"extensions\""))
                expectsKey = true
            case "[":
                stack.append(Container(isObject: false, isExtensions: false))
                expectsKey = false
            case "}", "]":
                _ = stack.popLast()
                expectsKey = false
            case ",":
                expectsKey = stack.last?.isObject == true
            default:
                break
            }
            out.append(c)
            i += 1
        }
        return String(out)
    }

    /// Splits comma-separated keys into one entry per extension. The same extension listed twice is an error: picking one of its target lists would be arbitrary. Spellings that differ only in case (`R` and `r`) are allowed, as they always were; `RoutingEngine` picks between them.
    static func expand(_ grouped: [String: [TargetConfig]]) throws -> [String: [TargetConfig]] {
        var expanded: [String: [TargetConfig]] = [:]
        // Sorted so a config with several problems always reports the same one.
        for (key, targets) in grouped.sorted(by: { $0.key < $1.key }) {
            for part in key.split(separator: ",", omittingEmptySubsequences: false) {
                let ext = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if ext.isEmpty {
                    throw ConfigError("extension key \"\(key)\" contains an empty extension")
                }
                guard expanded[ext] == nil else {
                    throw ConfigError("extension \"\(ext)\" is listed more than once")
                }
                expanded[ext] = targets
            }
        }
        return expanded
    }

    // MARK: - Scanning

    /// Reads the key at `start` plus any `, "key"` that follow, returning them joined into one string literal (with the skipped whitespace after it) and the index just past the last key.
    private static func keyList(_ scalars: [Unicode.Scalar], from start: Int) -> (scalars: [Unicode.Scalar], end: Int) {
        var end = stringEnd(scalars, from: start)
        var joined = Array(scalars[start..<end])
        var whitespace: [Unicode.Scalar] = []

        while true {
            let comma = skipWhitespace(scalars, from: end)
            guard comma < scalars.count, scalars[comma] == "," else { break }
            let next = skipWhitespace(scalars, from: comma + 1)
            guard next < scalars.count, scalars[next] == "\"" else { break }
            let nextEnd = stringEnd(scalars, from: next)

            joined.removeLast() // closing quote
            joined.append(",")
            joined.append(contentsOf: scalars[(next + 1)..<nextEnd])
            whitespace.append(contentsOf: scalars[end..<comma])
            whitespace.append(contentsOf: scalars[(comma + 1)..<next])
            end = nextEnd
        }
        return (joined + whitespace, end)
    }

    /// Index just past the closing quote of the string literal opening at `start` (or the end of input if it is unterminated).
    private static func stringEnd(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        var i = start + 1
        while i < scalars.count {
            if scalars[i] == "\\" {
                i += 2
            } else if scalars[i] == "\"" {
                return i + 1
            } else {
                i += 1
            }
        }
        return scalars.count
    }

    private static func skipWhitespace(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        var i = start
        while i < scalars.count, scalars[i].properties.isWhitespace { i += 1 }
        return i
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}
