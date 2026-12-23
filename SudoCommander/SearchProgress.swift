import Foundation
import os

/// One sample from the current search. A count of visited entries includes
/// non-matches. Only content checks have a known denominator after discovery.
struct SearchProgressSnapshot: Sendable {
    let engine: SearchEngine?
    let entriesChecked: Int
    let filesChecked: Int
    let totalFiles: Int?
    let searchesContents: Bool
    let location: URL?
    let checkingContents: Bool
    let elapsed: TimeInterval
    let waitingForNetwork: Bool

    var fraction: Double? {
        guard let totalFiles, totalFiles > 0 else { return nil }
        return min(1, Double(filesChecked) / Double(totalFiles))
    }

    var clock: String {
        let seconds = Int(elapsed)
        return seconds < 3600
            ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    /// Show a folder during discovery and an actual in-flight file while
    /// checking contents. URL.path is purely lexical, even on a slow share.
    func displayPath(root: URL) -> String {
        guard let location else { return root.path }
        return checkingContents ? location.path : location.deletingLastPathComponent().path
    }
}

/// A separate instance per search. Producers update only small counters and
/// URLs under a lock. No main-queue dispatch or filesystem lookup per update.
final class SearchProgress: Sendable {
    private struct State {
        var engine: SearchEngine?
        var visited = 0
        var latestEntry: URL?
        var discovered = 0
        var checked = 0
        var total: Int?
        var inFlight: [URL] = []
        var network = false
        var lastActivity: TimeInterval

        mutating func recordActivity() {
            if network { lastActivity = ProcessInfo.processInfo.systemUptime }
        }
    }

    private let started: TimeInterval
    private let state: OSAllocatedUnfairLock<State>
    private let contentFilter: (@Sendable (FileItem) -> Bool)?

    init(content: NaturalSearchFilter? = nil, started: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.started = started
        self.state = OSAllocatedUnfairLock(initialState: State(lastActivity: started))
        if var content {
            content.contentText = ""
            contentFilter = NaturalLanguageSearch.predicate(for: content)
        } else {
            contentFilter = nil
        }
    }

    func setEngine(_ engine: SearchEngine) {
        state.withLock { $0.engine = engine }
    }

    func setNetworkVolume(_ network: Bool) {
        state.withLock { $0.network = network }
    }

    func visited(_ url: URL) {
        state.withLock {
            $0.visited += 1
            $0.latestEntry = url
            $0.recordActivity()
        }
    }

    /// The lister sets the engine before returning its stream. Injected
    /// streams without a lister still need the content reader's filter.
    var filtersContentAtSource: Bool {
        contentFilter != nil && state.withLock { $0.engine != nil }
    }

    func includeCandidate(_ item: FileItem) -> Bool {
        guard let contentFilter else { return true }
        guard !item.isDirectoryLike, item.url.isFileURL, contentFilter(item) else { return false }
        discoveredFile()
        return true
    }

    func discoveredFile() {
        state.withLock { $0.discovered += 1 }
    }

    func finishedDiscovery() {
        guard contentFilter != nil else { return }
        state.withLock { $0.total = $0.discovered }
    }

    func checkingFile(_ url: URL) {
        state.withLock {
            $0.inFlight.append(url)
            $0.recordActivity()
        }
    }

    func checkedFile(_ url: URL) {
        state.withLock {
            if let index = $0.inFlight.firstIndex(of: url) { $0.inFlight.remove(at: index) }
            $0.checked += 1
            $0.recordActivity()
        }
    }

    /// Avoid flashing on fast searches. Stop polling as soon as the panel
    /// releases this search, even if a blocked file operation is still unwinding.
    @MainActor
    func sample(_ publish: @escaping @MainActor (SearchProgressSnapshot) -> Bool) {
        Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                while publish(snapshot()) {
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                // Cancellation ends the sampler.
            }
        }
    }

    func snapshot(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SearchProgressSnapshot {
        state.withLock {
            SearchProgressSnapshot(engine: $0.engine, entriesChecked: $0.visited, filesChecked: $0.checked,
                                   totalFiles: $0.total, searchesContents: contentFilter != nil,
                                   location: $0.inFlight.first ?? $0.latestEntry, checkingContents: !$0.inFlight.isEmpty,
                                   elapsed: max(0, now - started), waitingForNetwork: $0.network && now - $0.lastActivity >= 5)
        }
    }
}
