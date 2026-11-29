import AppKit
import AppRouterCore

/// The "Validate Config…" summary (Update03), moved out of `AppController` (audit 20261111, Architecture) so the controller stays focused on routing.
enum ConfigValidationReport {

    /// Pure-ish validation summary used by the Validate Config action. Reads the file, then
    /// classifies the outcome as valid, valid-with-missing-paths, or invalid.
    static func make(for url: URL) -> (title: String, body: String, style: NSAlert.Style) {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            return ("Can’t read config", "Couldn’t read \(url.path):\n\n\(error.localizedDescription)", .critical)
        }
        let config: RouterConfig
        do {
            config = try ConfigLoader.load(jsonc: raw)
        } catch let error as ConfigError {
            return ("Config is invalid", "\(error.message)\n\nThe previously loaded config is still active.", .critical)
        } catch {
            return ("Config is invalid", "\(error.localizedDescription)\n\nThe previously loaded config is still active.", .critical)
        }

        let extCount = config.extensions.count
        let urlCount = config.urls.count
        let summary = "\(extCount) extension\(extCount == 1 ? "" : "s"), "
            + "\(urlCount) URL rule\(urlCount == 1 ? "" : "s")"
            + (config.default != nil ? ", plus a default target." : ".")

        let missing = missingTargetPaths(in: config)
        if missing.isEmpty {
            return ("Config is valid ✓",
                    "JSONC parsed and the routing table is valid.\n\n\(summary)\n\nAll referenced apps were found on disk.",
                    .informational)
        }
        let list = missing.map { "•  “\($0.name)” → \($0.path)" }.joined(separator: "\n")
        return ("Config is valid, with warnings",
                "JSONC parsed and the routing table is valid.\n\n\(summary)\n\n"
                    + "⚠️ \(missing.count) referenced path\(missing.count == 1 ? "" : "s") not found on disk:\n\(list)\n\n"
                    + "These targets will report “App not found” until the paths are corrected.",
                .warning)
    }

    /// Every target whose primary app/exec/browser path does not exist on disk.
    private static func missingTargetPaths(in config: RouterConfig) -> [(name: String, path: String)] {
        var missing: [(name: String, path: String)] = []
        func check(_ target: TargetConfig) {
            // Expand wildcards first (Update04) so a pattern that *does* resolve to a real
            // bundle isn't falsely reported as missing.
            let resolved = TargetPathExpander.expand(target)
            if let path = TargetResolver.primaryExecutablePath(for: resolved),
               !FileManager.default.fileExists(atPath: path) {
                missing.append((target.name, path))
            }
        }
        for targets in config.extensions.values { targets.forEach(check) }
        for rule in config.urls { rule.targets.forEach(check) }
        if let fallback = config.default { check(fallback) }
        return missing
    }
}
