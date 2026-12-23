import SwiftUI
import AppKit

// MARK: - Column navigator (ADR 0005)
//
// Transient, purely navigational browser in Finder column style (NSBrowser).
// It opens from the panel's control strip, next to the back/forward buttons,
// and starts at the current folder. Only folders expand; files are leaves.
// "Landing" (double-click, Return or "Go here") closes the popover and
// navigates the panel into the chosen folder. The panel then again has
// exactly one current directory, so cursor, selection, F5/F6, compare and
// sync work as usual. The navigator never becomes a file-operations surface,
// and it is no view mode.

/// SwiftUI content of the column-navigator popover: header, column browser and footer.
///
/// Reports the landing folder through `onChoose` (double-click, Return or "Go here")
/// and dismissal through `onCancel`.
struct ColumnNavigatorView: View {
    let rootURL: URL
    /// The panels' "show hidden files" setting; the navigator follows it.
    var showHidden = false
    let onChoose: (URL) -> Void
    let onCancel: () -> Void

    @State private var selected: URL?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.split.3x1")
                    .foregroundStyle(.secondary)
                Text("Browse folders")
                    .font(.headline)
                Spacer(minLength: 12)
                Text(rootURL.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider()

            ColumnBrowserView(
                rootURL: rootURL,
                showHidden: showHidden,
                onSelectionChange: { selected = $0 },
                onChoose: onChoose
            )
            .frame(width: ColumnBrowserView.defaultSize.width, height: ColumnBrowserView.defaultSize.height)

            Divider()

            HStack(spacing: 10) {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 8)
                Text(selected?.lastPathComponent ?? "")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Go here") {
                    if let selected { onChoose(selected) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .frame(width: 640)
        .onChange(of: rootURL) { _, _ in selected = nil }
    }
}

/// Read-only `NSBrowser` wrapper that shows native Miller columns for navigating folders.
///
/// Directories are expandable branches; files are shown as leaves for orientation only.
struct ColumnBrowserView: NSViewRepresentable {
    let rootURL: URL
    /// Lists hidden entries too, as the panels do with "show hidden files" on.
    var showHidden = false
    var onSelectionChange: (URL?) -> Void = { _ in }
    let onChoose: (URL) -> Void

    /// Returns whether the URL points to a directory, following symlinks.
    ///
    /// `.isDirectoryKey` describes a symbolic link itself, never its target, so a link is
    /// followed once more: a link to a folder is a directory; a link to a file, a dangling
    /// link and a link cycle are not (a cycle resolves to its own path). Cheap otherwise:
    /// `listing(of:showHidden:)` prefetches the resource values.
    /// - Returns: `true` for a directory or a link to one; `false` for a file or when the
    ///   resource values cannot be read.
    nonisolated static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        if values.isDirectory == true { return true }
        guard values.isSymbolicLink == true else { return false }
        return (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// The folder the panel opens when the navigator lands on `url`.
    ///
    /// A folder lands on itself, a folder link on its target — the panel opens a folder
    /// link the same way (`PanelViewModel.enter()`), because a link URL cannot be listed.
    /// A file, a link to a file and a dangling link land on the folder that holds them.
    nonisolated static func landingTarget(for url: URL) -> URL {
        guard isDirectory(url) else { return url.deletingLastPathComponent() }
        return isSymbolicLink(url) ? url.resolvingSymlinksInPath() : url
    }

    private nonisolated static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    /// Lists the contents of a folder for the browser, directories first.
    ///
    /// Directories come first (naturally sorted, expandable), then files (leaves), so that
    /// while clicking through you can see whether you are in the right folder. Hidden entries
    /// are skipped unless `showHidden`, which follows the panels' setting.
    /// Static and UI-free, so unit tests call it directly.
    /// - Parameters:
    ///   - url: The folder to list.
    ///   - showHidden: Whether hidden entries are listed too.
    /// - Returns: The sorted directory entries; an empty array if the folder cannot be read.
    nonisolated static func entries(of url: URL, showHidden: Bool = false) -> [URL] {
        listing(of: url, showHidden: showHidden).map(\.url)
    }

    /// `entries(of:)` plus the branch flag of each entry, worked out once.
    ///
    /// The coordinator runs it off the main thread.
    /// A folder link is listed through its target: `contentsOfDirectory` refuses a URL
    /// whose last component is a link. A link to an enclosing folder cannot hang the
    /// browser either — it lists one level per click.
    nonisolated static func listing(of url: URL, showHidden: Bool = false) -> [(url: URL, isDirectory: Bool)] {
        let folder = isSymbolicLink(url) ? url.resolvingSymlinksInPath() : url
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let all = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: showHidden ? [] : [.skipsHiddenFiles])) ?? []
        let flagged = all.map { (url: $0, isDirectory: isDirectory($0)) }
        func sortedByName(_ entries: [(url: URL, isDirectory: Bool)]) -> [(url: URL, isDirectory: Bool)] {
            entries.sorted {
                $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
            }
        }
        return sortedByName(flagged.filter(\.isDirectory)) + sortedByName(flagged.filter { !$0.isDirectory })
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSBrowser {
        let browser = NSBrowser()
        browser.delegate = context.coordinator
        browser.target = context.coordinator
        browser.action = #selector(Coordinator.singleClick(_:))
        browser.doubleAction = #selector(Coordinator.doubleClick(_:))
        browser.allowsMultipleSelection = false
        browser.allowsEmptySelection = true
        browser.hasHorizontalScroller = true
        browser.autohidesScroller = false
        browser.minColumnWidth = 150
        browser.reusesColumns = true
        context.coordinator.browser = browser
        context.coordinator.rootURL = rootURL
        browser.loadColumnZero()
        return browser
    }

    func updateNSView(_ browser: NSBrowser, context: Context) {
        // Adopt the current closures (SwiftUI may recreate the view).
        let hiddenChanged = context.coordinator.owner.showHidden != showHidden
        context.coordinator.owner = self
        if context.coordinator.rootURL != rootURL || hiddenChanged {
            context.coordinator.rootURL = rootURL
            context.coordinator.clearCache()
            browser.loadColumnZero()
        }
    }

    /// The size of the browser in the popover; `ColumnNavigatorView` frames it to this.
    static let defaultSize = CGSize(width: 620, height: 320)

    /// The browser takes the size SwiftUI proposes, never its own fitting size.
    ///
    /// Without this method macOS 14 sizes the representable by the browser's fitting
    /// size. An `NSBrowser` whose columns are still loading reports a few points of
    /// height, so the browser in the "Browse folders" popover collapses to a 20-pt
    /// strip and the columns never appear. macOS 26 fills the proposal either way.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSBrowser, context: Context) -> CGSize? {
        Self.size(for: proposal)
    }

    /// The proposed size, with `defaultSize` for unspecified or unbounded dimensions.
    static func size(for proposal: ProposedViewSize) -> CGSize {
        func bounded(_ value: CGFloat?, default fallback: CGFloat) -> CGFloat {
            guard let value, value.isFinite else { return fallback }
            return value
        }
        return CGSize(width: bounded(proposal.width, default: defaultSize.width),
                      height: bounded(proposal.height, default: defaultSize.height))
    }

    /// `NSBrowser` delegate and target that lists folders in the background and caches the results.
    final class Coordinator: NSObject, NSBrowserDelegate {
        /// Value copy with the current closures — refreshed in `updateNSView`.
        var owner: ColumnBrowserView
        var rootURL = URL(fileURLWithPath: "/")
        weak var browser: NSBrowser?
        private var cache: [URL: [URL]] = [:]
        /// Branch flags of the listed entries, from the background listing: for a link
        /// the answer needs a look at its target, which `isLeafItem` (main thread, once
        /// per row) must not take.
        private var isBranch: [URL: Bool] = [:]
        private var inFlight: Set<URL> = []
        /// Bumped by `clearCache()`.
        ///
        /// A listing that started before belongs to an older root or hidden-files
        /// setting and must not fill the cache when it finishes late.
        private(set) var generation = 0

        /// Creates a coordinator for the given browser view, starting at its root URL.
        init(_ owner: ColumnBrowserView) {
            self.owner = owner
            self.rootURL = owner.rootURL
        }

        /// Discards all cached folder listings and pending-load markers.
        func clearCache() {
            cache.removeAll(); isBranch.removeAll(); inFlight.removeAll()
            generation += 1
        }

        /// Stores the finished background listing of `url` — unless the cache was
        /// cleared since the listing started.
        ///
        /// - Returns: Whether the listing was stored.
        @discardableResult
        func store(_ listing: [(url: URL, isDirectory: Bool)], for url: URL, startedIn started: Int) -> Bool {
            guard started == generation else { return false }
            cache[url] = listing.map(\.url)
            for entry in listing { isBranch[entry.url] = entry.isDirectory }
            inFlight.remove(url)
            return true
        }

        /// Children of a folder, never listed synchronously.
        ///
        /// NSBrowser calls the delegate methods on the main thread; a
        /// `contentsOfDirectory` on an SMB/AFP mount or a huge folder would freeze
        /// the UI. The first access starts a background load and returns [];
        /// once the cache is filled, the affected column is reloaded.
        private func children(of url: URL) -> [URL] {
            if let cached = cache[url] { return cached }
            if !inFlight.contains(url) {
                inFlight.insert(url)
                let showHidden = owner.showHidden
                let started = generation
                Task.detached(priority: .userInitiated) {
                    let listing = ColumnBrowserView.listing(of: url, showHidden: showHidden)
                    await MainActor.run { [weak self] in
                        guard let self, self.store(listing, for: url, startedIn: started) else { return }
                        self.reloadColumn(showingChildrenOf: url)
                    }
                }
            }
            return []
        }

        /// Reloads the column whose parent is `parent` (after the
        /// background listing), so the initially empty column fills up.
        private func reloadColumn(showingChildrenOf parent: URL) {
            guard let browser else { return }
            for col in 0...max(0, browser.lastColumn)
            where (browser.parentForItems(inColumn: col) as? URL) == parent {
                browser.reloadColumn(col)
                return
            }
        }

        private func url(for item: Any?) -> URL { (item as? URL) ?? rootURL }

        // MARK: NSBrowserDelegate (item-based)

        func rootItem(for browser: NSBrowser) -> Any? { rootURL }

        func browser(_ browser: NSBrowser, numberOfChildrenOfItem item: Any?) -> Int {
            children(of: url(for: item)).count
        }
        func browser(_ browser: NSBrowser, child index: Int, ofItem item: Any?) -> Any {
            let kids = children(of: url(for: item))
            return index < kids.count ? kids[index] : rootURL
        }
        func browser(_ browser: NSBrowser, isLeafItem item: Any?) -> Bool {
            // Files = leaves (no disclosure triangle), folders and folder links =
            // branch. Listed rows take the flag of the background listing; only
            // the root is checked here — NO eager `contentsOfDirectory` (the full
            // listing runs only on open).
            guard let url = item as? URL else { return false }
            if let isBranch = isBranch[url] { return !isBranch }
            return !ColumnBrowserView.isDirectory(url)
        }
        func browser(_ browser: NSBrowser, objectValueForItem item: Any?) -> Any? {
            (item as? URL)?.lastPathComponent ?? ""
        }

        private func selectedURL(in browser: NSBrowser) -> URL? {
            let col = browser.selectedColumn
            guard col >= 0 else { return nil }
            let row = browser.selectedRow(inColumn: col)
            guard row >= 0 else { return nil }
            return browser.item(atRow: row, inColumn: col) as? URL
        }

        @objc func singleClick(_ sender: NSBrowser) {
            owner.onSelectionChange(selectedURL(in: sender))
        }
        @objc func doubleClick(_ sender: NSBrowser) {
            if let url = selectedURL(in: sender) { owner.onChoose(url) }
        }
    }
}
