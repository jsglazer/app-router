# app-router

[![GitHub release](https://img.shields.io/github/v/release/jsglazer/app-router?logo=github)](https://github.com/jsglazer/app-router/releases) [![License](https://img.shields.io/badge/License-MIT-blue.svg)](https://github.com/jsglazer/app-router/blob/main/LICENSE) [![Made with Claude](https://img.shields.io/badge/Made_with-Claude-D97756?logo=anthropic)](https://claude.ai) [![CI](https://github.com/jsglazer/app-router/actions/workflows/ci.yml/badge.svg)](https://github.com/jsglazer/app-router/actions/workflows/ci.yml) [![CodeQL](https://github.com/jsglazer/app-router/actions/workflows/codeql.yml/badge.svg)](https://github.com/jsglazer/app-router/actions/workflows/codeql.yml) [![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/jsglazer/app-router/badge)](https://securityscorecards.dev/viewer/?uri=github.com/jsglazer/app-router) [![Swift 6.0](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org) [![Gemini Flash Antigravity](https://img.shields.io/badge/Gemini%20Flash-Antigravity-4f86f7?logo=google-gemini&logoColor=white)](https://github.com/google-gemini)

A lightweight, local-first macOS router for files and URLs — a slim alternative to OpenIn 4. When you open a file or a link, app-router picks the destination from a single JSONC config: a specific app for a file extension, or a specific browser (and Chrome profile) for a URL. When more than one destination matches, it shows a cursor-aligned popup you can drive with the mouse, the arrow keys, or number keys.

No settings GUI, no background bloat. The entire configuration is one hot-reloaded JSONC file you can back up, diff, and version like any other dotfile.

## Features

- **Extension routing** — map a file extension, or several at once, to one or more apps or shell executables.
- **URL routing** — route URLs to a browser or a specific Chrome/Chromium profile using regex rules. A plain browser target opens the URL in the **already-running** instance instead of spawning a fresh copy.
- **Wildcard app paths** — a target's `app`/`exec`/`browser`/`bin` path may contain a glob (`*`, `?`, `[…]`), so an app whose bundle name embeds a fast-moving version — `texstudio-4.9.5-osx-m1.app` — keeps routing across updates via a pattern like `/Applications/texstudio-*.app`. The pattern is resolved against the filesystem at launch; if several matching versions are present, the most recently modified wins.
- **Cursor popup selector** — appears only when two or more targets match; mouse, ↑/↓ navigation, and 1–9 direct selection, all handled locally (no Accessibility permission required). Opening several such files at once (e.g. selecting three `.md` files and pressing ⌘O) shows one popup at a time, in order — each file gets its own choice, and cancelling one moves on to the next. The app's version number is shown at the bottom right.
- **JSONC config** — comments allowed; validated and **hot-reloaded** on save.
- **Atomic reloads** — a bad edit is rejected as a whole and the last-known-good config stays active, so a typo never breaks routing. The file watcher survives atomic/editor "save-as-replace" writes (vim, most editors) and coalesces a burst of save events into a single reload. If `config.jsonc` disappears for longer (a sync tool, a `git checkout` of your dotfiles, a delete and recreate), the watcher watches the config folder and reloads as soon as the file comes back; meanwhile the menu-bar item shows `⇄⚠︎` with a message, and the last loaded config stays active.
- **Non-blocking errors** — reload and startup config failures surface through the menu-bar item (and a notification), never a modal that seizes the app.
- **Validate config on demand** — a **Validate Config…** menu item re-parses `config.jsonc` (JSONC → decode → schema) *and* checks that every referenced app/exec/browser actually exists on disk, reporting the result in a single alert: valid, valid-with-warnings (which paths are missing), or invalid (the exact parse/schema error).
- **Missing-app errors** — a mistyped or missing target path surfaces a clear "App not found" message (with the offending path) instead of a silent no-op `open`.
- **Single instance** — only one menu-bar helper stays resident. If macOS launches a duplicate (e.g. a stray registered copy, or an App-Translocated download), that instance routes the open event it was launched for and then quits, so you never end up with two `⇄` icons.
- **Runs only from Applications** — app-router runs only from `/Applications` or `~/Applications`, so a stray copy (a `dist/` build, a Dropbox backup, a DMG opened in place) can't take over as the default handler. If macOS launches such a copy, it passes the file or link it was launched with on to the installed copy and quits; if that hand-off fails it says so in an alert. For testing a dev build, bypass with `open --env APP_ROUTER_ALLOW_ANY_LOCATION=1 dist/app-router.app` or `defaults write com.jsglazer.app-router AllowAnyLocation -bool YES`.
- **No shell** — every target is executed as an argv array via `Process`; the file path or URL is always a discrete argument, so nothing in the config can be interpreted as shell syntax.
- **Config-driven default handler** — app-router registers itself as the macOS default handler for exactly the extensions/URL schemes your config uses, and **nothing else**. Add an extension and save; it takes the type over (recording the prior handler). Remove it and save; it hands the type back to whoever owned it before. Any extension works, including ones macOS has no named type for (e.g. `.rdata`) — no app rebuild needed — but app-router never claims an over-broad supertype like "all plain text."
- **Loop-safe system fallback** — a `system: true` target dispatches to the handler that owned the type *before* app-router registered itself, so making app-router the default handler can't create an open→app-router→open routing loop.
- **Headless CLI harness** — `--route` resolves and prints targets without opening anything, so configs are testable end-to-end. Malformed CLI usage is a hard error, never a stray GUI launch.
- **Unified logging** — route decisions, reload results, and registration outcomes are logged under subsystem `com.jsglazer.app-router` (view with `log stream --predicate 'subsystem == "com.jsglazer.app-router"'`). Routed URLs, file paths and launch argv are logged as private (hashed) values, so login links, reset tokens and query strings never land in the system log in plain text; target names stay readable.

## Requirements

- macOS 14 or later

## Install

1. Download **`app-router-<version>.dmg`** from the [latest release](https://github.com/jsglazer/app-router/releases/latest).
2. Open the DMG and drag **app-router** onto the **Applications** shortcut.
3. Launch it from Applications. It runs as a menu-bar helper (a `⇄` item, no Dock icon).
4. On launch and on every config save, app-router automatically registers as the default handler for the extensions/URL schemes your config uses — macOS prompts you to approve each new type once. Use the menu-bar item → **Register as Default Handler…** to (re)apply on demand.

That's it — a real `.app` bundle is what lets macOS deliver Finder/browser open events and lets app-router register as a default handler, and the DMG ships exactly that.

> The released DMG is signed with a Developer ID and notarized, so it opens with a normal double-click. A locally built, ad-hoc-signed DMG will prompt Gatekeeper on first launch — right-click the app ▸ **Open** once to approve it.

### Setting up on another Mac

The DMG is self-contained — no repo, toolchain, or Apple Developer account needed on the target machine.

1. Install and launch as above. On first launch app-router writes a starter config to `~/.config/app-router/config.jsonc` (it never uses `~/Library/Application Support`).
2. Edit that file to match *that* Mac. The config references apps by absolute path, so any app that lives somewhere else — or isn't installed there at all — must be fixed up or removed:

   ```sh
   open -e "$HOME/.config/app-router/config.jsonc"
   ```

   Save; the app validates and hot-reloads immediately. `app-router --validate` reports problems without launching the UI.
3. To reuse your main Mac's routing table, copy the whole config over rather than retyping it, then correct any paths:

   ```sh
   scp ~/.config/app-router/config.jsonc othermac:.config/app-router/config.jsonc
   ```

4. Approve the handler prompts. Registration is per-machine LaunchServices state, so macOS asks again on the new Mac the first time each type is claimed.

Adding an extension is a config edit only — no rebuild — so copying the config is all a new Mac needs.

## Build from source

Requires the Swift 6 toolchain (Xcode 16+).

```sh
git clone https://github.com/jsglazer/app-router.git
cd app-router
Scripts/make-dmg.sh          # -> dist/app-router-<version>.dmg (build + bundle + sign + package)
```

`Scripts/make-dmg.sh` builds the release binary, wraps it in the `.app` bundle, code-signs it, and produces the drag-to-Applications DMG. It adapts to your keychain automatically:

| What's in your keychain | Result |
| --- | --- |
| A **Developer ID Application** identity + a notarytool profile (`app-router-notary`) | Hardened-runtime signed, **notarized & stapled** |
| A Developer ID identity only | Hardened-runtime signed (not notarized) |
| Neither | **Ad-hoc** signed — fine for local use |

Override detection with `SIGN_IDENTITY=…`, `NOTARY_PROFILE=…`, or `SKIP_NOTARIZE=1`. Regenerate the app icon with `Scripts/make-icon.sh`.

For CLI-only use you can skip packaging entirely — `swift build -c release` drops a bare `app-router` binary in `.build/release/` that runs `--route`, `--validate`, etc. directly. Run the test suite with `swift test`.

## Usage

Launch the app to run as a menu-bar helper. On first run it writes a starter config to:

```
~/.config/app-router/config.jsonc
```

Edit that file and save — the app validates and reloads it automatically. The menu-bar item lets you reveal the config in Finder, **Validate Config…** on demand (checks the JSONC parses and that every referenced app exists on disk), or register app-router as a default handler.

### CLI

```sh
app-router --route <url|path>     # print the resolved target(s) without opening anything
app-router --test-url <url|path>  # alias of --route
app-router --validate             # validate the config and exit (non-zero on error)
app-router --config <path>        # use an alternate config file (also honored for GUI launch)
app-router --help
```

An unrecognized flag, or a flag missing its value, prints usage to stderr and exits `64` (`EX_USAGE`) — it never falls through to launching the GUI. Running with no CLI flags launches the menu-bar helper.

`--route` is the headless harness — it prints each resolved target and the exact argv that would be executed:

```
$ app-router --route https://github.com/foo
SINGLE for url https://github.com/foo
  Chrome — Work
  argv: ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--profile-directory=Profile 1", "https://github.com/foo"]
```

## Configuration

The config is JSONC (JSON with `//` and `/* */` comments). Comment delimiters inside string values — e.g. `http://` or a regex — are preserved.

```jsonc
{
  // File extension -> ordered candidate targets. Two or more => cursor popup.
  "extensions": {
    "md": [
      { "name": "DevMarkdown",  "app": "/Applications/DevMarkdown.app" },
      { "name": "Sublime Text", "app": "/Applications/Sublime Text.app" }
    ],
    // One entry can cover several extensions.
    "txt","json","css": [
      { "name": "Sublime Text", "app": "/Applications/Sublime Text.app" },
      { "name": "TextEdit",     "app": "/System/Applications/TextEdit.app" }
    ],
    "sh": [
      { "name": "Run",          "exec": "/usr/local/bin/handle", "args": ["--verbose"] }
    ],
    "tex": [
      // Wildcard survives version-stamped renames on every update.
      { "name": "TeXstudio",    "app": "/Applications/texstudio-*.app" }
    ]
  },

  // URL rules: a regex tested against the URL. Every matching rule contributes targets.
  "urls": [
    {
      "match": "github\\.com",
      "targets": [
        { "name": "Chrome — Work", "browser": "/Applications/Google Chrome.app", "profile": "Profile 1" }
      ]
    }
  ],

  // Optional fallback when nothing matches. system:true defers to the macOS default handler.
  "default": { "name": "System Default", "system": true }
}
```

### Several extensions, one set of apps

An `extensions` entry can name more than one extension. Both spellings do the same thing:

- `"md","txt","sh": [ … ]` — a list of quoted extensions. This is an app-router addition to JSONC, so an editor that checks JSON syntax will flag it.
- `"md, txt, sh": [ … ]` — one comma-separated key, which is valid JSON.

Each extension may appear only once; repeating it in a second group is reported as a config error. Matching ignores case, so `"r"` covers `.r` and `.R`. If a config has both `"R"` and `"r"`, the lowercase entry is used.

### Target kinds

A target names exactly one destination:

| Field | Meaning | Executed as |
| --- | --- | --- |
| `app` | GUI application bundle | `open -a <app> <input>` |
| `exec` (+ optional `args`) | shell executable / script | `<exec> <args…> <input>` |
| `browser` | browser bundle | `open -a <browser> <input>` — opens in the running instance |
| `browser` + `profile` | Chromium browser with a specific profile | `<browser-binary> --profile-directory=<id> <input>` |
| `system: true` | the macOS default handler | `open <input>`, or `open -b <previous-handler>` when app-router is itself the default (loop-safe) |

The `--profile-directory` launch is **Chromium-only** — it applies to Chrome, Chromium, Edge, Brave, and the like, which understand the flag and coordinate a direct binary launch into their single running instance. Non-Chromium browsers (Safari, Firefox) ignore the flag and don't coordinate a direct launch, so a `profile` on such a target is ignored and it routes via `open -a` — opening the URL in the running browser rather than spawning a new copy each time.

Paths for `app`, `exec`, `browser`, and `bin` must be **absolute** (start with `/`); a relative path is rejected at validation time with a clear message rather than failing silently at launch. Each path may contain a shell glob (`*`, `?`, `[…]`) — handy for version-stamped bundles like `/Applications/texstudio-*.app` — resolved to the real path on disk at launch (newest match wins if several are present). An absolute path that doesn't exist on disk (a typo, or a wildcard that matches nothing) is caught too — **Validate Config…** lists it up front, and opening a file that routes to it surfaces a clear "App not found" error instead of a silent failure.

### Routing policy

- **0 matches** → the configured `default` fallback, or a surfaced no-route error if none is set.
- **1 match** → opens immediately, no popup.
- **2+ matches** → the cursor-aligned popup selector.

### Handled types & default-handler registration

macOS Launch Services only makes an app the default handler for a type the app's `Info.plist` covers. app-router's `Info.plist` covers every file type through one catch-all `public.data` document type with `LSHandlerRank` **None** — macOS never picks app-router on its own for that entry; it is only what lets app-router *ask* to become the default for the specific types your config names, including dynamic (`dyn.*`) types for extensions macOS doesn't know (e.g. `.rdata`). It also declares a set of specific document types (Markdown, JSON, JSONC, YAML, XML, HTML, CSV, TAB, PDF, SVG, RTF, CSS, Python, shell, plain text, TeX, R, Rout) at rank Alternate, plus URL schemes (`http`/`https`). app-router never *claims* an over-broad supertype like `public.text` or `public.data`, which would silently make it the default for far more than your config names. Plain text (`public.plain-text`) is claimed only when the config routes `txt`; other files that reach app-router through that type, such as `.log`, go back to the prior plain-text handler when the config has no rule for them.

Registration is **config-driven and automatic**. On launch and on every config save, app-router reconciles the OS default handlers to your config:

- Each file extension in `extensions` is resolved to its system UTI, and app-router registers itself as the default handler for it (recording the handler that owned it before, so a `system: true` fallback can dispatch back without looping). When several types share an extension, the system's preferred type is claimed plus any alternate that `Info.plist` declares explicitly — undeclared alternates are left alone (`.ts` is also an MPEG-2 video type).
- When URL rules are present, app-router claims the `http`/`https` handler role; with no URL rules, it leaves the browser role alone.
- Removing an extension (or all URL rules) and saving **hands the type back** to its recorded prior handler — app-router doesn't remain a stale default.
- An extension that resolves only to an over-broad type can't be registered; the menu-bar status lists it by name rather than silently doing nothing. `Scripts/plistaddreg.py <ext>` is now optional: it declares a named type for an extension (useful to pin one of several competing types), followed by `Scripts/reregister.sh`.
- If restoring a prior handler fails (you deny the prompt, or that app is no longer installed), app-router keeps the record and retries on the next reconcile instead of forgetting where the type came from.
- Reconciliation passes never overlap. Launch, a config save and **Register as Default Handler…** can all ask for one while macOS is still showing an approval prompt; requests made during a pass are combined into a single follow-up pass with the newest config.
- If macOS refuses or you deny a change, the menu-bar status names the type, alongside any extensions that can't be registered. Only the type an extension's files actually get counts as a failure: when several types share an extension (`.md` is `net.daringfireball.markdown` or `public.markdown`, depending on the Mac), a refusal on the unused one is only logged.

Prior handlers are recorded in `~/.config/app-router/handler-state.json`, which is written atomically and mirrored to `handler-state.json.bak`. If the main file is ever unreadable, it is kept as `handler-state.json.corrupt` and the backup is used.

macOS prompts you to approve each *new* type once; types already pointing at app-router are skipped, so a save that adds nothing new prompts for nothing. The **Register as Default Handler…** menu item re-runs the same reconciliation on demand. (Registration works out of the box when you install the `.app` from the DMG — see [Install](#install).)

## Architecture

- `AppRouterCore` — platform-agnostic domain logic (JSONC preprocessor, config model + validation, routing engine, target→argv resolver, hot-reload store). No AppKit, no I/O; 100% headlessly tested.
- `AppRouter` — the macOS shell: AppKit menu-bar UI, the borderless popup panel, the `Process`/Launch Services adapters, the serialized default-handler reconciler, the filesystem watcher, and the CLI.

Run the test suite with:

```sh
swift test
```

CI runs `swift build`, `swift test` and `swiftlint` on every push and pull request.

## License

[MIT](LICENSE) © Josh Glazer
