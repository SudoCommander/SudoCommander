import Foundation

/// Which engine `searchRecursively` uses to answer a recursive search.
///
/// Spotlight (`NSMetadataQuery`) reads a prebuilt index and is 10-100× faster.
/// It only covers indexed paths, typically `~`, `/Applications` and `/Library`.
/// Elsewhere, for example on non-indexed external disks or under `/opt`, the
/// filesystem engine walks the tree with `FileManager.enumerator`.
enum SearchEngine: Equatable {
    case spotlight
    case filesystem
}

/// Lists local directories and runs recursive name searches.
///
/// The listing and the filesystem engine run off the main thread. The Spotlight
/// engine handles its results on the main queue, because `NSMetadataQuery` needs a
/// run loop; it builds the result items there too.
///
/// Not `final`: tests subclass it to feed a controlled search stream.
class DirectoryLister {
    private let fileManager = FileManager.default

    /// Upper bound of hits per recursive search.
    ///
    /// Guards against unbounded memory growth on broad queries such as "a" on `~`.
    /// The panel says when a search hit the bound. A `var` so tests can lower it.
    nonisolated(unsafe) static var maxSearchResults = 10_000

    private let resourceKeys: Set<URLResourceKey> = [
        .nameKey,
        .localizedNameKey,
        .fileSizeKey,
        .fileIdentifierKey,
        .totalFileAllocatedSizeKey,
        .contentModificationDateKey,
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .isAliasFileKey,
        .isPackageKey,
        .isHiddenKey,
        .localizedTypeDescriptionKey,
        .volumeIsLocalKey,
        .volumeIsReadOnlyKey
    ]

    /// Lists the contents of a local directory on a detached task.
    ///
    /// Cancelling the calling task cancels the listing.
    ///
    /// - Parameters:
    ///   - url: The directory to list.
    ///   - showHidden: Whether hidden and dot files are included.
    /// - Returns: The ".." entry first (unless `url` is the root), then folders before
    ///   files, each group sorted by display name.
    /// - Throws: `CancellationError` when the task is cancelled; the error from
    ///   `FileManager.contentsOfDirectory(at:includingPropertiesForKeys:options:)`
    ///   if the directory cannot be read.
    func list(url: URL, showHidden: Bool) async throws -> [FileItem] {
        // A detached task does not inherit cancellation, and awaiting `.value`
        // does not forward it. The cancellation handler below bridges it, so
        // cancelling the panel's load also stops the listing (same pattern as
        // `DirectoryComparator.sha256(of:)`).
        let task = Task.detached(priority: .userInitiated) { [resourceKeys, fileManager] in
            var items: [FileItem] = []

            if let parent = url.parentDirectoryIfAvailable {
                items.append(FileItem(
                    id: "__parent__",
                    url: parent,
                    name: "..",
                    displayName: "..",
                    kind: .parent,
                    size: nil,
                    modificationDate: nil,
                    typeDescription: "",
                    isHidden: false,
                    isDirectoryLike: true
                ))
            }

            try Task.checkCancellation()

            let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
            let urls = try fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: options
            )

            try Task.checkCancellation()

            let mapped = urls.compactMap { entryURL in
                Self.makeFileItem(from: entryURL, resourceKeys: resourceKeys, showHidden: showHidden)
            }

            items.append(contentsOf: mapped.sortedForCommander())
            return items
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Recursive search (stream API)

    /// Searches `rootURL` recursively by name and streams the matches.
    ///
    /// The stream delivers items as they are found, so the panel shows the first
    /// matches quickly. Cancelling the consuming task ends the search through
    /// `continuation.onTermination`.
    ///
    /// - Parameters:
    ///   - rootURL: The folder to search below.
    ///   - query: Case-insensitive substring of the name; empty matches every entry.
    ///   - showHidden: Whether hidden entries and the contents of hidden folders are searched.
    ///   - extensions: Optional extension allowlist, with or without a leading dot.
    ///   - engine: Forces an engine; `nil` lets `chooseEngine` decide.
    ///   - limit: The number of results after which the stream stops; `nil` means
    ///     `maxSearchResults`. A content search passes `Int.max`: its candidates are
    ///     filtered afterwards, so the cap has to count the matches, not the candidates.
    ///   - progress: Per-search counters shared with the content reader, if present.
    ///   - onSkippedErrors: Called after a complete filesystem walk with the number of
    ///     entries that could not be read, if there were any. Not called when the walk
    ///     stops at `limit` or is cancelled, and never by the Spotlight engine.
    /// - Returns: A stream of matching items, each marked as a recursive search result.
    func searchRecursively(
        rootURL: URL,
        query: String,
        showHidden: Bool,
        extensions: [String] = [],
        engine: SearchEngine? = nil,
        limit: Int? = nil,
        progress: SearchProgress? = nil,
        onSkippedErrors: (@Sendable (Int) -> Void)? = nil
    ) -> AsyncThrowingStream<FileItem, Error> {
        let cap = limit ?? Self.maxSearchResults
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Normalize extensions: lowercase, without leading dot, drop
        // empties. Passed on to the engine predicates below.
        let normalizedExtensions = extensions
            .map { $0.lowercased() }
            .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
            .filter { !$0.isEmpty }

        // Engine rules and their reasons: see `chooseEngine`.
        let chosen = Self.chooseEngine(
            explicit: engine,
            query: trimmedQuery,
            extensions: normalizedExtensions,
            showHidden: showHidden,
            rootURL: rootURL
        )
        progress?.setEngine(chosen)
        switch chosen {
        case .spotlight:
            return spotlightSearch(
                rootURL: rootURL,
                query: trimmedQuery,
                extensions: normalizedExtensions,
                showHidden: showHidden,
                limit: cap,
                progress: progress
            )
        case .filesystem:
            return filesystemSearch(
                rootURL: rootURL,
                query: trimmedQuery,
                extensions: normalizedExtensions,
                showHidden: showHidden,
                limit: cap,
                progress: progress,
                onSkippedErrors: onSkippedErrors
            )
        }
    }

    /// Builds the Spotlight predicate from a name substring and extensions.
    ///
    /// The predicate is parsed from a format string. A programmatically built
    /// `NSCompoundPredicate` tree (nested, or with a single subpredicate) crashed with
    /// SIGABRT in `-[NSCompoundPredicate generateMetadataDescription]` and
    /// `-[NSMetadataQuery startQuery]`. `CONTAINS[cd]` matches case- and
    /// diacritic-insensitively. Unlike `LIKE`, it treats user wildcards (`*`, `?`) literally.
    ///
    /// - Parameters:
    ///   - query: Substring matched against the file name or the display name; empty = no name condition.
    ///   - extensions: Normalized extensions (lowercase, no dot), OR-combined via `ENDSWITH[cd]`.
    /// - Returns: Both conditions AND-combined, or a match-all predicate if both are empty.
    static func makeSpotlightPredicate(query: String, extensions: [String]) -> NSPredicate {
        var formatParts: [String] = []
        var args: [Any] = []
        if !query.isEmpty {
            formatParts.append("(kMDItemFSName CONTAINS[cd] %@ OR kMDItemDisplayName CONTAINS[cd] %@)")
            args.append(query)
            args.append(query)
        }
        if !extensions.isEmpty {
            let extPredicates = extensions.map { _ in "kMDItemFSName ENDSWITH[cd] %@" }
            formatParts.append("(\(extPredicates.joined(separator: " OR ")))")
            for ext in extensions {
                args.append(".\(ext)")
            }
        }
        if formatParts.isEmpty {
            return NSPredicate(format: "kMDItemFSName LIKE '*'")
        }
        let format = formatParts.joined(separator: " AND ")
        return NSPredicate(format: format, argumentArray: args)
    }

    /// Chooses the search engine for a recursive search.
    ///
    /// An explicit engine always wins. Otherwise the filesystem engine is used in
    /// three cases:
    /// - A match-all search (no query, no extensions). Spotlight's
    ///   `kMDItemFSName LIKE '*'` predicate delivered no reliable notifications
    ///   (0 hits in a subtree with dozens of files).
    /// - `showHidden == true`. The Spotlight index holds no hidden files and no
    ///   contents of dot folders (`.ssh/`, …), but the search must find what the
    ///   panel lists.
    /// - A root inside a dot folder (see `rootLiesInHiddenSubtree(_:)`).
    ///
    /// All other searches follow the root path (see `searchEngine(for:)`). An
    /// extension-only query (`*.pdf`) thus still uses Spotlight: its `ENDSWITH`
    /// predicate lets the index pre-filter, so non-matching files do not use up
    /// `maxSearchResults`.
    ///
    /// - Parameters:
    ///   - explicit: An engine forced by the caller, or `nil`.
    ///   - query: The trimmed name substring.
    ///   - extensions: The normalized extension allowlist.
    ///   - showHidden: Whether hidden files are shown in the panel.
    ///   - rootURL: The search root.
    /// - Returns: The engine to use.
    static func chooseEngine(
        explicit: SearchEngine?,
        query: String,
        extensions: [String],
        showHidden: Bool,
        rootURL: URL
    ) -> SearchEngine {
        if let explicit { return explicit }
        if query.isEmpty && extensions.isEmpty { return .filesystem }
        if showHidden { return .filesystem }
        // Below a dot folder the index holds nothing, even with `showHidden` off:
        // `mdfind -onlyin ~/.claude` returns 0 hits for existing files.
        if Self.rootLiesInHiddenSubtree(rootURL) { return .filesystem }
        return Self.searchEngine(for: rootURL)
    }

    /// Returns `true` if a path component of the root starts with a dot ("/Users/x/.claude/…").
    ///
    /// Deliberately only this cheap name check. Folders hidden by the `UF_HIDDEN` flag
    /// without a leading dot are rare; for them `searchEngine(for:)` decides.
    static func rootLiesInHiddenSubtree(_ rootURL: URL) -> Bool {
        rootURL.standardizedFileURL.pathComponents.contains { component in
            component.hasPrefix(".") && component != "." && component != ".."
        }
    }

    /// Selects the engine based on the root path.
    ///
    /// Spotlight is used only below folders that are reliably indexed: the home folder,
    /// `/Applications`, `/System/Applications`, `/Library` and `/Users/Shared`. Other
    /// paths, such as external disks, `/opt` or `/private/var/log`, use the filesystem
    /// engine, so the search stays complete.
    static func searchEngine(for rootURL: URL) -> SearchEngine {
        let path = rootURL.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let indexedPrefixes: [String] = [
            home,
            "/Applications",
            "/System/Applications",
            "/Library",
            "/Users/Shared"
        ]
        if indexedPrefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return .spotlight
        }
        return .filesystem
    }

    // MARK: - Spotlight engine

    /// Charge the limit only after a visible candidate has been handled.
    /// An unreadable candidate can be retried in a later notification.
    struct SpotlightDelivery {
        private var delivered = Set<String>()

        mutating func process(count: Int, limit: Int, pathAt: (Int) -> String?, deliver: (String) -> Bool) -> Bool {
            var rejectedThisBatch = Set<String>()
            for index in 0..<count {
                if delivered.count >= limit { return true }
                guard let path = pathAt(index), !delivered.contains(path), !rejectedThisBatch.contains(path) else { continue }
                if deliver(path) { delivered.insert(path) } else { rejectedThisBatch.insert(path) }
            }
            return delivered.count >= limit
        }
    }

    /// Spotlight engine: runs an `NSMetadataQuery` and streams its results.
    ///
    /// The predicate comes from `makeSpotlightPredicate(query:extensions:)`. The query
    /// posts progress notifications while gathering and a final one when done. They can
    /// repeat results, so hits are deduplicated by path. Results are handled on the
    /// main queue, `makeFileItem` included.
    ///
    /// Safeguards:
    /// - The ancestors of a hit are checked against the hidden filter. `makeFileItem`
    ///   checks only the last component and would accept `~/Documents/.git/file.txt`.
    /// - `ContinuationBox` drops notifications that arrive after `onTermination`, so no
    ///   item is built for a finished stream.
    /// - `CancelState` prevents `start()` after `stop()` when the termination overtakes
    ///   the dispatched start.
    /// - Result cap: the stream stops after `limit` visible candidates. Content
    ///   searches use an uncapped source and limit confirmed matches instead.
    private func spotlightSearch(
        rootURL: URL,
        query: String,
        extensions: [String],
        showHidden: Bool,
        limit: Int,
        progress: SearchProgress?
    ) -> AsyncThrowingStream<FileItem, Error> {
        let keys = resourceKeys
        return AsyncThrowingStream { continuation in
            let mdq = NSMetadataQuery()
            mdq.searchScopes = [rootURL]
            // A format string, not an `NSCompoundPredicate` tree: see `makeSpotlightPredicate`.
            mdq.predicate = Self.makeSpotlightPredicate(query: query, extensions: extensions)

            // Paths already handled; the notifications repeat results.
            var delivery = SpotlightDelivery()

            // Holds the continuation until the termination clears it; late
            // notifications then do nothing.
            final class ContinuationBox: @unchecked Sendable {
                var continuation: AsyncThrowingStream<FileItem, Error>.Continuation?
                init(_ c: AsyncThrowingStream<FileItem, Error>.Continuation) { self.continuation = c }
            }
            let box = ContinuationBox(continuation)

            // Prevents a `start()` after the termination (see the doc comment).
            final class CancelState: @unchecked Sendable {
                var didStart = false
                var cancelPending = false
            }
            let state = CancelState()

            // `NSMetadataQuery` and the observer tokens are not Sendable. This
            // holder lets the `@Sendable` termination and start closures capture
            // them. The `@unchecked` promise holds because every access runs on
            // the main queue (the panel calls in from the main actor).
            final class QueryResources: @unchecked Sendable {
                let mdq: NSMetadataQuery
                var observers: [NSObjectProtocol] = []
                init(_ mdq: NSMetadataQuery) { self.mdq = mdq }
            }
            let resources = QueryResources(mdq)

            let process: () -> Void = { [weak mdq] in
                guard let mdq, let cont = box.continuation else { return }
                mdq.disableUpdates()
                defer { mdq.enableUpdates() }
                let reachedLimit = delivery.process(count: mdq.resultCount, limit: limit, pathAt: { index in
                    (mdq.result(at: index) as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String
                }, deliver: { path in
                    // Hidden filter over all ancestors: with `showHidden` off,
                    // nothing below a hidden folder is yielded.
                    if !showHidden, Self.isPathInHiddenSubtree(path, rootURL: rootURL) {
                        return false
                    }
                    let url = URL(fileURLWithPath: path)
                    if let item = Self.makeFileItem(from: url, resourceKeys: keys, showHidden: showHidden) {
                        var streamItem = item
                        streamItem.isRecursiveSearchResult = true
                        // A visible path rejected by the content prefilter is still
                        // handled. Repeated notifications must not count it again.
                        guard progress?.includeCandidate(streamItem) != false else { return true }
                        if case .enqueued = cont.yield(streamItem) { return true }
                    }
                    return false
                })
                if reachedLimit {
                    cont.finish()
                    box.continuation = nil
                }
            }

            let center = NotificationCenter.default
            let opQueue = OperationQueue.main
            let progressObs = center.addObserver(
                forName: .NSMetadataQueryGatheringProgress,
                object: mdq,
                queue: opQueue,
                using: { _ in process() }
            )
            let updateObs = center.addObserver(
                forName: .NSMetadataQueryDidUpdate,
                object: mdq,
                queue: opQueue,
                using: { _ in process() }
            )
            let doneObs = center.addObserver(
                forName: .NSMetadataQueryDidFinishGathering,
                object: mdq,
                queue: opQueue,
                using: { _ in
                    process()
                    guard box.continuation != nil else { return }
                    progress?.finishedDiscovery()
                    box.continuation?.finish()
                    box.continuation = nil
                }
            )
            // The termination closure reaches the observers only through `resources`.
            resources.observers = [progressObs, updateObs, doneObs]

            continuation.onTermination = { _ in
                DispatchQueue.main.async {
                    box.continuation = nil
                    if state.didStart {
                        resources.mdq.stop()
                    } else {
                        // `start()` is still queued: suppress it.
                        state.cancelPending = true
                    }
                    let nc = NotificationCenter.default
                    for observer in resources.observers {
                        nc.removeObserver(observer)
                    }
                }
            }

            // Start on the main queue: `NSMetadataQuery` needs a run loop. If the
            // termination runs between this dispatch and the start,
            // `cancelPending` prevents the start. If `start()` fails, finish the
            // stream immediately instead of leaving the search running.
            DispatchQueue.main.async {
                if state.cancelPending { return }
                state.didStart = true
                if !resources.mdq.start() {
                    box.continuation?.finish()
                    box.continuation = nil
                    let nc = NotificationCenter.default
                    for observer in resources.observers {
                        nc.removeObserver(observer)
                    }
                }
            }
        }
    }

    /// Checks whether `path` lies under a hidden directory within `rootURL`.
    ///
    /// A component counts as hidden when it starts with a dot. All components between
    /// `rootURL` and the file are checked; `makeFileItem` checks the file name itself
    /// against `isHidden`.
    ///
    /// - Parameters:
    ///   - path: The absolute path of a search hit.
    ///   - rootURL: The search root.
    /// - Returns: `true` if an ancestor below the root is a dot folder, and also
    ///   (conservatively) if `path` is not inside `rootURL` at all.
    static func isPathInHiddenSubtree(_ path: String, rootURL: URL) -> Bool {
        // Resolve symlinks on both sides: Spotlight reports resolved paths while
        // `rootURL` may go through a symbolic link (e.g. /tmp or a user symlink).
        let rootPath = FileOperationService.canonicalPath(for: rootURL)
        let normalized = FileOperationService.canonicalPath(for: URL(fileURLWithPath: path))
        // Containment at a path boundary ("/Doc" must not contain "/Documents/x"),
        // compared case-insensitively: Spotlight may spell the path in another case
        // ("/users/…"). Case folding only decides containment, which suits the
        // default case-insensitive APFS; the components below keep their spelling.
        let foldedRoot = rootPath.lowercased()
        let foldedPath = normalized.lowercased()
        let rootPrefix = foldedRoot == "/" ? "/" : foldedRoot + "/"
        guard foldedPath == foldedRoot || foldedPath.hasPrefix(rootPrefix) else {
            // Outside the root: treat the path as hidden, so the hit is dropped.
            // Spotlight's search scope should prevent this.
            return true
        }
        let relative = String(normalized.dropFirst(rootPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // The last component is the file itself; `makeFileItem` classifies it.
        let components = relative.split(separator: "/").map(String.init)
        guard components.count > 1 else { return false }
        let ancestors = components.dropLast()
        return ancestors.contains { $0.hasPrefix(".") }
    }

    /// Re-stat only known search hits after a rename. A stopped search must not resume a directory walk.
    static func renamedSearchHits(_ urls: [URL], from old: URL, to new: URL, showHidden: Bool) async -> [FileItem] {
        await Task.detached(priority: .userInitiated) {
            let keys = DirectoryLister().resourceKeys
            guard let top = Self.makeFileItem(from: new, resourceKeys: keys, showHidden: showHidden) else { return [] }
            let oldPath = old.standardizedFileURL.path
            return urls.compactMap { url in
                let path = url.standardizedFileURL.path
                var hit: FileItem
                if path == oldPath {
                    hit = top
                } else {
                    guard top.kind == .directory, path.hasPrefix(oldPath + "/") else { return nil }
                    let suffix = String(path.dropFirst(oldPath.count + 1))
                    guard let child = Self.makeFileItem(from: new.appendingPathComponent(suffix),
                                                        resourceKeys: keys, showHidden: showHidden) else { return nil }
                    hit = child
                }
                hit.isRecursiveSearchResult = true
                return hit
            }
        }.value
    }

    // MARK: - Filesystem engine (fallback)

    /// Filesystem engine: walks the tree with `FileManager.enumerator` and streams the matches.
    ///
    /// The cheap checks of the name and the extension (no stat call) run first. Only a
    /// candidate gets the more expensive `makeFileItem`. Saves 30-50 % of CPU time on
    /// large trees.
    private func filesystemSearch(
        rootURL: URL,
        query: String,
        extensions: [String],
        showHidden: Bool,
        limit: Int,
        progress: SearchProgress?,
        onSkippedErrors: (@Sendable (Int) -> Void)? = nil
    ) -> AsyncThrowingStream<FileItem, Error> {
        let keys = resourceKeys
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) { [fileManager] in
                // The enumerator does not follow symbolic links, so link cycles
                // cannot occur. Package contents (.app and other bundles) are skipped.
                var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
                if !showHidden { options.insert(.skipsHiddenFiles) }
                // Errors (permission denied, dead mounts, I/O) are counted, and the
                // walk goes on. A complete walk reports the count (`onSkippedErrors`),
                // so the panel can say that the list is partial.
                let skippedErrors = SkippedErrorCounter()
                progress?.setNetworkVolume((try? rootURL.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false)
                guard let enumerator = fileManager.enumerator(
                    at: rootURL,
                    includingPropertiesForKeys: Array(keys),
                    options: options,
                    errorHandler: { _, _ in skippedErrors.increment(); return true }
                ) else {
                    continuation.finish()
                    return
                }

                let extensionSet = Set(extensions)

                var yieldCount = 0
                while let entryURL = enumerator.nextObject() as? URL {
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    if yieldCount >= limit {
                        continuation.finish()
                        return
                    }
                    // Report every inspected entry, including long stretches with no matches.
                    progress?.visited(entryURL)
                    // Cheap match first: `lastPathComponent` needs no stat call.
                    // Typical queries match < 1 % of the entries, so this skips
                    // 99 % of the `makeFileItem` stat calls. An empty query matches
                    // everything: the panel filters queries without a name part
                    // (`>5MB`, `kind:folder`) afterwards.
                    if !query.isEmpty {
                        let pathComponent = entryURL.lastPathComponent
                        guard pathComponent.localizedCaseInsensitiveContains(query) else {
                            continue
                        }
                    }
                    // Extension check, also without a stat call: an allowlist
                    // (only PDFs, say) filters before `makeFileItem`.
                    if !extensionSet.isEmpty {
                        let ext = entryURL.pathExtension.lowercased()
                        guard extensionSet.contains(ext) else { continue }
                    }
                    // Only now: full FileItem build with a stat call.
                    guard let item = Self.makeFileItem(from: entryURL, resourceKeys: keys, showHidden: showHidden) else {
                        continue
                    }
                    // No `skipDescendants()` for a matching link: the enumerator
                    // never follows links, and the call would apply to the next
                    // directory it descends into. That folder would vanish from
                    // the results.
                    var streamItem = item
                    streamItem.isRecursiveSearchResult = true
                    yieldCount += 1
                    if progress?.includeCandidate(streamItem) != false {
                        continuation.yield(streamItem)
                    }
                }
                let skipped = skippedErrors.value
                if skipped > 0 { onSkippedErrors?(skipped) }
                if !Task.isCancelled { progress?.finishedDiscovery() }
                continuation.finish()
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Counts the errors of one enumeration run.
    ///
    /// The enumerator's error handler is an escaping closure. This lock-protected class
    /// lets it count without capturing a mutable local variable of the detached task.
    private final class SkippedErrorCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    // MARK: - Mapping

    /// Builds the row for one local URL from its resource values.
    ///
    /// - Returns: The item, or `nil` if the resource values cannot be read or the entry
    ///   is hidden while `showHidden` is off.
    private static func makeFileItem(from entryURL: URL, resourceKeys: Set<URLResourceKey>, showHidden: Bool) -> FileItem? {
        guard let values = try? entryURL.resourceValues(forKeys: resourceKeys) else { return nil }
        let name = values.name ?? entryURL.lastPathComponent
        let isDotHidden = name.hasPrefix(".")
        let isHidden = values.isHidden == true || isDotHidden
        if !showHidden && isHidden { return nil }

        let isDirectory = values.isDirectory == true
        let isPackage = values.isPackage == true
        let isSymlink = values.isSymbolicLink == true
        let isAlias = values.isAliasFile == true
        let isRegular = values.isRegularFile == true

        let kind: FileItem.Kind
        if isPackage {
            kind = .package
        } else if isDirectory {
            kind = .directory
        } else if isSymlink {
            kind = .symbolicLink
        } else if isAlias {
            kind = .alias
        } else if isRegular {
            kind = .regularFile
        } else {
            kind = .other
        }

        // Kind column: the system's `localizedTypeDescription`, as Finder shows it
        // ("PNG image", "Folder"). Without a system value the fallback is the kind
        // of a stand-in with the same extension (`FileItem.standardTypeDescription`).
        let typeDescription = values.localizedTypeDescription
            ?? FileItem.standardTypeDescription(
                forExtension: entryURL.pathExtension,
                isDirectoryLike: isDirectory && !isPackage)

        return FileItem(
            id: entryURL.path,
            url: entryURL,
            name: name,
            displayName: values.localizedName ?? name,
            kind: kind,
            size: values.fileSize.map(Int64.init),
            modificationDate: values.contentModificationDate,
            typeDescription: typeDescription,
            isHidden: isHidden,
            isDirectoryLike: isDirectory && !isPackage,
            allocatedSize: values.totalFileAllocatedSize.map(Int64.init),
            listedInode: values.fileIdentifier,
            volumeMayLackTrash: !TrashAvailability.decide(trashFolderFound: false,
                                                          volumeIsLocal: values.volumeIsLocal,
                                                          volumeIsReadOnly: values.volumeIsReadOnly)
        )
    }
}

extension Array where Element == FileItem {
    /// Returns the default listing order: ".." first, then folders before files,
    /// each group sorted by display name (Finder-like number ordering).
    func sortedForCommander() -> [FileItem] {
        sorted { lhs, rhs in
            if lhs.isParentEntry { return true }
            if rhs.isParentEntry { return false }
            if lhs.isDirectoryLike != rhs.isDirectoryLike { return lhs.isDirectoryLike && !rhs.isDirectoryLike }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }
}

private extension URL {
    var parentDirectoryIfAvailable: URL? {
        let parent = deletingLastPathComponent()
        return parent.path == path ? nil : parent
    }
}
