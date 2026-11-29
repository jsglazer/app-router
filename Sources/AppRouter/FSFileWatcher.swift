import Foundation
import AppRouterCore

/// Whether the config watcher is actually able to see changes.
enum WatchHealth: Equatable, Sendable {
    /// Watching the config file itself.
    case watching
    /// The config file is gone; watching its folder until it reappears.
    case waitingForFile
    /// Neither the file nor its folder can be watched; polling with backoff.
    case failed
}

/// Production `FileWatcher` backed by a `DispatchSourceFileSystemObject`.
///
/// Editors save in ways that swap the file out from under an open descriptor — atomic (write temp → rename over target) or vim-style (rename original → write new). This implementation handles that with:
///   • **Retry re-arm** — on rename/delete it re-opens with a short retry loop so a transiently-missing file (the replacement landing a beat later) doesn't kill the watcher (audit M1).
///   • **Parent-directory fallback** (audit 20261111, Reliability) — if the file is still missing after the retries (slow sync tools, `git checkout`, a manual delete and recreate), it watches the containing folder and re-arms as soon as the file reappears, instead of giving up for the rest of the session. If even the folder can't be opened it keeps polling with exponential backoff. Every transition is reported through `onHealthChange` so the shell can show a menu-bar warning.
///   • **Debounce** — change notifications are coalesced into a single `onChange` after a quiet window, so multi-event saves read the file once, after it has settled.
public final class FSFileWatcher: FileWatcher, @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "app-router.filewatcher")
    private var source: DispatchSourceFileSystemObject?
    private var directorySource: DispatchSourceFileSystemObject?
    private var onChange: (@Sendable () -> Void)?
    private var debounceWorkItem: DispatchWorkItem?
    private var isActive = false
    private var health: WatchHealth?
    private var pollDelay: TimeInterval
    private let onHealthChange: (@Sendable (WatchHealth) -> Void)?

    private let debounceInterval: DispatchTimeInterval
    private let rearmRetryDelay: DispatchTimeInterval
    private let maxRearmRetries: Int
    private let initialPollDelay: TimeInterval
    private let maxPollDelay: TimeInterval

    init(
        url: URL,
        debounceInterval: DispatchTimeInterval = .milliseconds(150),
        rearmRetryDelay: DispatchTimeInterval = .milliseconds(100),
        maxRearmRetries: Int = 5,
        initialPollDelay: TimeInterval = 1,
        maxPollDelay: TimeInterval = 30,
        onHealthChange: (@Sendable (WatchHealth) -> Void)? = nil
    ) {
        self.url = url
        self.debounceInterval = debounceInterval
        self.rearmRetryDelay = rearmRetryDelay
        self.maxRearmRetries = maxRearmRetries
        self.initialPollDelay = initialPollDelay
        self.maxPollDelay = maxPollDelay
        self.pollDelay = initialPollDelay
        self.onHealthChange = onHealthChange
    }

    public func start(onChange: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.onChange = onChange
            self.isActive = true
            self.arm(retriesLeft: self.maxRearmRetries)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isActive = false
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
            self.teardownFile()
            self.teardownDirectory()
            self.onChange = nil
        }
    }

    /// (Re)opens the file and installs the dispatch source. If the file is momentarily absent (mid atomic-save), retries a few times, then falls back to watching the folder.
    private func arm(retriesLeft: Int) {
        guard isActive else { return }
        teardownFile()
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            if retriesLeft > 0 {
                queue.asyncAfter(deadline: .now() + rearmRetryDelay) { [weak self] in
                    self?.arm(retriesLeft: retriesLeft - 1)
                }
            } else {
                watchDirectory()
            }
            return
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend],
            queue: queue
        )
        // Capture the source weakly to avoid a retain cycle (audit L6): read the event mask off `self.source` rather than a strong capture of `src`.
        src.setEventHandler { [weak self] in
            guard let self, let events = self.source?.data else { return }
            self.scheduleDebouncedChange()
            // Editors that replace the file invalidate our fd; re-arm on those events.
            if events.contains(.rename) || events.contains(.delete) {
                self.arm(retriesLeft: self.maxRearmRetries)
            }
        }
        src.setCancelHandler { close(descriptor) }
        source = src
        src.resume()
        teardownDirectory()
        pollDelay = initialPollDelay
        report(.watching)
    }

    /// The file stayed missing through every re-arm retry: watch its folder and re-arm when it reappears.
    private func watchDirectory() {
        guard isActive else { return }
        teardownDirectory()
        let directory = url.deletingLastPathComponent().path
        let descriptor = open(directory, O_EVTONLY)
        guard descriptor >= 0 else {
            Log.config.error("config watcher can't open \(directory, privacy: .public); retrying in the background")
            report(.failed)
            schedulePoll()
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .link],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            guard let self, let events = self.directorySource?.data else { return }
            if events.contains(.rename) || events.contains(.delete) {
                // The folder itself moved or vanished: its descriptor is now useless.
                self.teardownDirectory()
                self.report(.failed)
                self.schedulePoll()
            } else {
                self.fileMayHaveReappeared()
            }
        }
        src.setCancelHandler { close(descriptor) }
        directorySource = src
        src.resume()
        Log.config.notice("config file missing; watching its folder until it reappears")
        report(.waitingForFile)
        // The file may have landed between the last re-arm attempt and the folder watch starting.
        fileMayHaveReappeared()
    }

    private func fileMayHaveReappeared() {
        guard isActive, FileManager.default.fileExists(atPath: url.path) else { return }
        arm(retriesLeft: maxRearmRetries)
        // The file was recreated, so its contents are new: reload once it settles.
        scheduleDebouncedChange()
    }

    /// Last resort when even the folder can't be watched: try again later, backing off up to `maxPollDelay`.
    private func schedulePoll() {
        let delay = pollDelay
        pollDelay = min(pollDelay * 2, maxPollDelay)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isActive, self.source == nil, self.directorySource == nil else { return }
            if FileManager.default.fileExists(atPath: self.url.path) {
                self.fileMayHaveReappeared()
            } else {
                self.watchDirectory()
            }
        }
    }

    /// Coalesce a burst of filesystem events (a single save often fires several) into one `onChange`, fired only after the file has been quiet for `debounceInterval`.
    private func scheduleDebouncedChange() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func report(_ newHealth: WatchHealth) {
        guard newHealth != health else { return }
        health = newHealth
        onHealthChange?(newHealth)
    }

    private func teardownFile() {
        source?.cancel()
        source = nil
    }

    private func teardownDirectory() {
        directorySource?.cancel()
        directorySource = nil
    }
}
