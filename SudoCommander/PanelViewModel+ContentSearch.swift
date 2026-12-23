// Content search ("Find text"): the `text:` token of the search query keeps only
// files whose content contains the text. The check runs in the background via
// ContentSearcher; results are cached per text and re-applied in batches.
import Foundation

extension PanelViewModel {

    /// Files per background batch (checked concurrently).
    private static let contentScanBatchSize = 8

    /// The query the search runs with: the typed query, or in the "Content" search
    /// mode its plain words turned into a content search (see `effectiveQuery(_:content:)`).
    var effectiveSearchQuery: String {
        Self.effectiveQuery(searchQuery, content: usesContentSearchMode)
    }

    /// Builds the query for the search mode.
    ///
    /// In the "Name" mode the query is used as typed. In the "Content" mode all tokens
    /// without filter syntax form one `text:"…"` phrase. Filters keep their meaning:
    /// `*.pdf`, `ext:`, `kind:`, `>5MB`, `<2026-01-01` and an explicit `text:`.
    /// Example: "invoice 2026 *.pdf" searches PDFs for the text "invoice 2026".
    ///
    /// - Parameters:
    ///   - raw: The query as typed.
    ///   - content: Whether the "Content" search mode is on.
    /// - Returns: The trimmed query to parse.
    static func effectiveQuery(_ raw: String, content: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard content, !trimmed.isEmpty else { return trimmed }
        var filters: [String] = []
        var words: [String] = []
        for token in SearchQueryParser.tokenize(trimmed) {
            let lower = token.lowercased()
            let isExtensionFilter: Bool = {
                guard token.hasPrefix("*."), token.count > 2 else { return false }
                let ext = token.dropFirst(2)
                return !ext.contains("*") && !ext.contains(".")
            }()
            let isRangeFilter: Bool = {
                guard token.hasPrefix(">") || token.hasPrefix("<"), token.count > 1 else { return false }
                let arg = String(token.dropFirst())
                return SearchQueryParser.parseSize(arg) != nil || SearchQueryParser.parseDate(arg) != nil
            }()
            let isFilter = lower.hasPrefix("text:") || lower.hasPrefix("ext:") || lower.hasPrefix("kind:")
                || (token.hasPrefix("name:") && token.count > 5) || isExtensionFilter || isRangeFilter
            if isFilter {
                // Tokens with a space came from quotes; quote them again for the parser.
                filters.append(token.contains(" ") ? "\"\(token)\"" : token)
            } else {
                words.append(token)
            }
        }
        if !words.isEmpty { filters.append("text:\"\(words.joined(separator: " "))\"") }
        return filters.joined(separator: " ")
    }

    /// The text of an active content search, or `nil` — passed to the viewers so they
    /// open at the term (see `ViewerFind`).
    var activeContentSearchText: String? {
        let text = SearchQueryParser.parse(effectiveSearchQuery).contentText
        return text.isEmpty ? nil : text
    }

    /// Puts the content-search term on the system find pasteboard before a file opens in another app.
    ///
    /// ⌘G in that app then finds the term right away. Without an active content search
    /// nothing happens.
    func prepareFindForExternalOpen() {
        if let text = activeContentSearchText { ViewerFind.setFindPasteboard(text) }
    }

    /// Whether to offer "Search contents instead": a local name search that found nothing.
    var suggestsContentSearch: Bool {
        !searchInContent && isSearching && supportsContentAndSubfolderSearch
            && !isSearchingRecursively && !isLoading
            && items.allSatisfy(\.isParentEntry)
            && SearchQueryParser.parse(searchQuery).contentText.isEmpty
            && !SearchQueryParser.parse(Self.effectiveQuery(searchQuery, content: true)).contentText.isEmpty
    }

    /// Keeps the files from `items` whose content contains the query's `text:` term.
    ///
    /// Without a `text:` term the items pass unchanged. A new term resets the cached
    /// results. Files not checked yet are queued for the background scan and appear
    /// once they match. The ".." entry stays. Folders never match. A symbolic link is
    /// left out while its target file is listed. Remote and archive panels are not
    /// searched; only ".." remains.
    ///
    /// - Parameters:
    ///   - items: The items after name, extension, size, date and kind filters.
    ///   - query: The effective search query (see `effectiveSearchQuery`).
    /// - Returns: The items confirmed to contain the text so far.
    func contentSearchFilter(_ items: [FileItem], query: String) -> [FileItem] {
        let text = query.isEmpty ? "" : SearchQueryParser.parse(query).contentText
        guard !text.isEmpty else {
            if !contentCacheText.isEmpty { resetContentSearch() }
            if contentSearchUnsupported { contentSearchUnsupported = false }
            return items
        }
        if text != contentCacheText {
            resetContentSearch()
            contentCacheText = text
        }
        let unsupported = !supportsContentAndSubfolderSearch
        if contentSearchUnsupported != unsupported { contentSearchUnsupported = unsupported }
        guard !unsupported else { return items.filter(\.isParentEntry) }

        var result: [FileItem] = []
        var newWork: [FileItem] = []
        for item in items {
            if item.isParentEntry {
                result.append(item)
                continue
            }
            guard !item.isDirectoryLike, item.url.isFileURL else { continue }
            switch contentMatchCache[item.id] {
            case true?: result.append(item)
            case false?: break
            case nil: if !contentScanQueued.contains(item.id) { newWork.append(item) }
            }
        }
        if !newWork.isEmpty { enqueueContentScan(newWork, text: text) }
        // Resolved paths from the background scan only: resolving here would
        // touch the file system on the main thread. Hits of the
        // recursive stream have none and are already filtered there.
        return ContentSearcher.withoutLinksToListedFiles(result) { self.contentCanonicalPaths[$0.id] }
    }

    /// Forgets all content results and stops the background scan.
    func resetContentSearch() {
        contentScanGeneration &+= 1
        contentScanTask?.cancel()
        contentScanTask = nil
        contentMatchCache = [:]
        contentCanonicalPaths = [:]
        contentScanQueue = []
        contentScanQueued = []
        contentCacheText = ""
        if contentScanRemaining != 0 { contentScanRemaining = 0 }
    }

    private func enqueueContentScan(_ items: [FileItem], text: String) {
        contentScanQueue.append(contentsOf: items)
        for item in items { contentScanQueued.insert(item.id) }
        contentScanRemaining += items.count
        guard contentScanTask == nil else { return }
        let generation = contentScanGeneration
        contentScanTask = Task { [weak self] in
            await self?.runContentScan(text: text, generation: generation)
        }
    }

    private func runContentScan(text: String, generation: UInt64) async {
        var lastApply = Date.distantPast
        while !Task.isCancelled, generation == contentScanGeneration,
              text == contentCacheText, !contentScanQueue.isEmpty {
            let batch = Array(contentScanQueue.prefix(Self.contentScanBatchSize))
            contentScanQueue.removeFirst(batch.count)
            let jobs = batch.map { (id: $0.id, url: $0.url) }
            // Child tasks are not main-actor isolated: the files are read off the main
            // thread, and a hit's resolved path (for the link check) is worked out there too.
            let results = await withTaskGroup(of: (FileItem.ID, Bool, String?).self) { group in
                for job in jobs {
                    group.addTask {
                        let hit = ContentSearcher.fileContains(job.url, text: text)
                        return (job.id, hit, hit ? job.url.resolvingSymlinksInPath().path : nil)
                    }
                }
                var collected: [(FileItem.ID, Bool, String?)] = []
                for await result in group { collected.append(result) }
                return collected
            }
            guard !Task.isCancelled, generation == contentScanGeneration, text == contentCacheText else { return }
            for (id, hit, path) in results {
                contentMatchCache[id] = hit
                if let path { contentCanonicalPaths[id] = path }
            }
            contentScanRemaining = max(0, contentScanRemaining - results.count)
            // Re-render at most every 150 ms, and always when the queue ran empty.
            if contentScanQueue.isEmpty || Date().timeIntervalSince(lastApply) > 0.15 {
                applyCurrentItems(preserveCursor: true)
                lastApply = Date()
            }
        }
        if generation == contentScanGeneration, text == contentCacheText { contentScanTask = nil }
    }
}

extension DirectoryLister {
    /// Stream confirmed matches while the folder walk and the content checks overlap.
    func searchResults(in rootURL: URL, filter parsed: NaturalSearchFilter, showHidden: Bool,
                       engine: SearchEngine?, progress: SearchProgress, checkContents: Bool,
                       onSkippedErrors: @escaping @Sendable (Int) -> Void) -> AsyncThrowingStream<FileItem, Error> {
        // At-source filter, handed to the engine for pre-filtering:
        // 1) The first name phrase (`namePhrases`). Every file that contains all
        //    phrases contains the first one, so it is a safe superset; the other
        //    phrases are filtered client-side (`NaturalLanguageSearch.apply`).
        //    Example: `"room list" pdf` → ["room list", "pdf"]. The phrase keeps
        //    its inner space, because Spotlight's CONTAINS matches multi-word
        //    substrings: `"invoice 2024"` finds only names with exactly this phrase.
        // 2) The extensions, passed through unchanged. Spotlight can then use an
        //    `ENDSWITH '.pdf'` predicate, so an extension-only query (`*.pdf`)
        //    does not use up the 10 000 cap with other files.
        let namePhrasesRaw = parsed.exactName.isEmpty ? parsed.namePhrases : [parsed.exactName]
        let atSourceExtensions = parsed.extensions
        // Strip control characters (Unicode Cc and Cf): pasted input can contain
        // them, and they corrupt the Spotlight predicate.
        let atSourceQuery = namePhrasesRaw
            .map { $0.components(separatedBy: .controlCharacters).joined() }
            .first(where: { !$0.isEmpty }) ?? ""

        let candidates = searchRecursively(
            rootURL: rootURL, query: atSourceQuery, showHidden: showHidden, extensions: atSourceExtensions,
            engine: engine, limit: checkContents ? Int.max : nil, progress: progress, onSkippedErrors: onSkippedErrors
        )
        guard checkContents else { return candidates }
        return ContentSearcher.matches(in: candidates, text: parsed.contentText, prefilter: parsed,
                                       limit: DirectoryLister.maxSearchResults, progress: progress)
    }
}

/// Both the stream and the progress timer flush this queue on the main actor.
/// A lone early match must reach the list even if no subsequent match arrives.
@MainActor
final class SearchResultBatch {
    var pending: [FileItem] = []
    private var lastFlush = ProcessInfo.processInfo.systemUptime

    func flushIfDue(into panel: PanelViewModel) {
        guard !pending.isEmpty else { return }
        // Each update re-sorts the list. Retain the adaptive 50 ms … 2 s
        // interval for large result sets rather than sorting on every tick.
        let now = ProcessInfo.processInfo.systemUptime
        let interval = min(2.0, 0.05 + Double(panel.recursiveSearchItems.count) / 4000)
        guard now - lastFlush >= interval else { return }
        panel.recursiveSearchItems.append(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
        lastFlush = now
        panel.applyCurrentItems(preserveCursor: true)
    }
}
