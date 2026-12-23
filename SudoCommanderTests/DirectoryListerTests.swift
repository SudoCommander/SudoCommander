import XCTest
@testable import SudoCommander

/// Tests for `DirectoryLister`: listing, recursive search, the choice of the search
/// engine and the Spotlight predicate. Also the folder size walk
/// (`computeDirectorySize(of:)`).
final class DirectoryListerTests: XCTestCase {

    func test_SpotlightLimitCountsOnlyDeliveredRowsAcrossRepeatedNotifications() {
        var delivery = DirectoryLister.SpotlightDelivery()
        var lookedUp: [String] = [], visible: [String] = []
        let first = [".hidden/file", "missing", "alpha"]
        func send(_ path: String) -> Bool {
            lookedUp.append(path)
            guard !path.hasPrefix("."), path != "missing" else { return false }
            visible.append(path)
            return true
        }
        XCTAssertFalse(delivery.process(count: first.count, limit: 2, pathAt: { first[$0] }, deliver: send))
        let next = first + ["missing", "beta", "extra"]
        XCTAssertTrue(delivery.process(count: next.count, limit: 2, pathAt: { next[$0] }, deliver: send))
        XCTAssertEqual(visible, ["alpha", "beta"])
        XCTAssertEqual(lookedUp.filter { $0 == "alpha" }, ["alpha"])
    }

    func test_SpotlightCanDeliverANewlyReadableRepeatedPathOnce() {
        var delivery = DirectoryLister.SpotlightDelivery(), readable = false, visible: [String] = []
        let paths = ["later", "present", "later"]
        func send(_ path: String) -> Bool {
            guard path != "later" || readable else { return false }
            visible.append(path)
            return true
        }
        XCTAssertFalse(delivery.process(count: paths.count, limit: 2, pathAt: { paths[$0] }, deliver: send))
        readable = true
        XCTAssertTrue(delivery.process(count: paths.count, limit: 2, pathAt: { paths[$0] }, deliver: send))
        XCTAssertEqual(visible, ["present", "later"])
    }

    /// The Spotlight hidden-subtree filter must be boundary-aware (no sibling-prefix
    /// match) and case-insensitive (Spotlight may report the index's spelling).
    /// Mirrors `test_SearchEngine_PrefixCheck_IsBoundaryAware`.
    func test_HiddenSubtreeFilter_BoundaryAndCaseFold() {
        let root = URL(fileURLWithPath: "/Users/me/Doc")

        // A sibling sharing the prefix lies outside root → filtered (true).
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/report.txt", rootURL: root))

        // The same path in the index's spelling lies inside root and is not
        // hidden → must not be dropped.
        XCTAssertFalse(DirectoryLister.isPathInHiddenSubtree(
            "/users/me/doc/sub/report.txt", rootURL: root))

        // Hidden ancestor still filters.
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Doc/.git/config", rootURL: root))
    }
    private var workDir: URL!
    private let lister = DirectoryLister()

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
        workDir = base.appendingPathComponent("DLT-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    /// A symbolic link must not hide the folder enumerated after it from the
    /// folder size: `skipDescendants()` after a link acts on the next folder
    /// (the pitfall of the recursive search, here in `computeDirectorySize(of:)`).
    func test_ComputeDirectorySize_SymlinksDoNotHideTheNextFolder() throws {
        let fm = FileManager.default
        for name in ["a", "b", "c", "d", "e"] {
            let folder = workDir.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 1000).write(to: folder.appendingPathComponent("f.bin"))
        }
        for name in ["al", "bl", "cl", "dl"] {
            try fm.createSymbolicLink(at: workDir.appendingPathComponent(name),
                                      withDestinationURL: workDir.appendingPathComponent("a/f.bin"))
        }
        XCTAssertEqual(computeDirectorySize(of: workDir).logical, 5000,
                       "links are not counted, and no folder is skipped")
    }

    private func createTree() throws {
        try "a".write(to: workDir.appendingPathComponent("alpha.txt"), atomically: true, encoding: .utf8)
        try "b".write(to: workDir.appendingPathComponent("beta.swift"), atomically: true, encoding: .utf8)
        try "c".write(to: workDir.appendingPathComponent(".hidden"), atomically: true, encoding: .utf8)
        let sub = workDir.appendingPathComponent("subdir")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "d".write(to: sub.appendingPathComponent("delta.md"), atomically: true, encoding: .utf8)
        try "e".write(to: sub.appendingPathComponent("alpha.log"), atomically: true, encoding: .utf8)
    }

    // MARK: - list

    func test_List_ShowHiddenFalse_OmitsDotFiles() async throws {
        try createTree()
        let items = try await lister.list(url: workDir, showHidden: false)
        let names = items.map(\.name).sorted()
        XCTAssertFalse(names.contains(".hidden"))
        XCTAssertTrue(names.contains("alpha.txt"))
        XCTAssertTrue(names.contains("beta.swift"))
        XCTAssertTrue(names.contains("subdir"))
        // ".." as parent must be included
        XCTAssertEqual(items.first?.kind, .parent)
    }

    func test_List_ShowHiddenTrue_IncludesDotFiles() async throws {
        try createTree()
        let items = try await lister.list(url: workDir, showHidden: true)
        let names = items.map(\.name)
        XCTAssertTrue(names.contains(".hidden"))
    }

    func test_List_DirectoriesSortFirst() async throws {
        try createTree()
        let items = try await lister.list(url: workDir, showHidden: false)
        // first item is '..' (parent), second should be the folder
        let nonParent = items.filter { !$0.isParentEntry }
        XCTAssertEqual(nonParent.first?.name, "subdir",
                       "folders should sort before files")
    }

    // MARK: - typeDescription (macOS standard)

    func test_List_TypeDescription_UsesSystemKindStrings() async throws {
        try createTree()
        let items = try await lister.list(url: workDir, showHidden: false)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        // Folders and files get the system kind string, not the bare extension
        // ("txt", "swift").
        XCTAssertFalse(byName["subdir"]?.typeDescription.isEmpty ?? true)
        XCTAssertNotEqual(byName["alpha.txt"]?.typeDescription, "txt")
        XCTAssertNotEqual(byName["beta.swift"]?.typeDescription, "swift")
        XCTAssertFalse(byName["alpha.txt"]?.typeDescription.isEmpty ?? true)
    }

    func test_StandardTypeDescription_DirectoryAndFallbacks() {
        XCTAssertEqual(FileItem.standardTypeDescription(forExtension: "txt", isDirectoryLike: true), String(localized: "Folder"))
        // Unknown or missing extension → generic Finder fallback.
        XCTAssertEqual(FileItem.standardTypeDescription(forExtension: "xq9zz7", isDirectoryLike: false), String(localized: "Document"))
        XCTAssertEqual(FileItem.standardTypeDescription(forExtension: "", isDirectoryLike: false), String(localized: "Document"))
        // Known extension → system description (locale-dependent,
        // so only check structurally).
        let zip = FileItem.standardTypeDescription(forExtension: "zip", isDirectoryLike: false)
        XCTAssertFalse(zip.isEmpty)
        XCTAssertNotEqual(zip, String(localized: "Document"))
    }

    /// Entries without a local file (archive contents, remote listings) get the
    /// same kind string as a local file of that name — the Finder kind
    /// ("Markdown document", "CSV Document"), not the UTType wording
    /// ("Markdown text file", "comma-separated values").
    func test_StandardTypeDescription_MatchesLocalFileKind() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        func localKind(_ name: String, directory: Bool = false, executable: Bool = false) throws -> String {
            let url = folder.appendingPathComponent(name, isDirectory: directory)
            if directory {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                let attributes: [FileAttributeKey: Any]? = executable ? [.posixPermissions: 0o755] : nil
                XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: attributes))
            }
            return try XCTUnwrap(url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription)
        }
        for suffix in ["md", "csv", "txt", "jpg", "pdf", "swift", "tar.gz"] {
            let name = "file." + suffix
            XCTAssertEqual(FileItem.standardTypeDescription(forExtension: (name as NSString).pathExtension, isDirectoryLike: false),
                           try localKind(name), suffix)
        }
        XCTAssertEqual(FileItem.standardTypeDescription(forName: "README", isDirectoryLike: false), try localKind("README"))
        XCTAssertEqual(FileItem.standardTypeDescription(forName: "tool", isDirectoryLike: false, isExecutable: true),
                       try localKind("tool", executable: true))
        XCTAssertEqual(FileItem.standardTypeDescription(forName: "Tool.app", isDirectoryLike: true),
                       try localKind("Tool.app", directory: true))
        XCTAssertEqual(FileItem.standardTypeDescription(forName: "Notes", isDirectoryLike: true),
                       try localKind("Notes", directory: true))
    }

    // MARK: - searchRecursively (stream API)

    /// Collects the search stream into a sorted array. It forces the filesystem
    /// engine, so the results do not depend on the engine heuristic; the temp
    /// folder is not in Spotlight's index scope anyway.
    private func collectResults(
        query: String,
        showHidden: Bool = false,
        extensions: [String] = []
    ) async throws -> [FileItem] {
        var collected: [FileItem] = []
        let stream = lister.searchRecursively(
            rootURL: workDir,
            query: query,
            showHidden: showHidden,
            extensions: extensions,
            engine: .filesystem
        )
        for try await item in stream {
            collected.append(item)
        }
        return collected.sortedForCommander()
    }

    /// A matching symlink must not hide the next folder from the results:
    /// `skipDescendants()` acts on the next directory, not on the link.
    func test_SearchRecursively_MatchingSymlink_DoesNotHideTheNextFolder() async throws {
        let fm = FileManager.default
        for folder in ["a", "b", "c", "c/sub", "d"] {
            try fm.createDirectory(at: workDir.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["a/a1.txt", "b/b1.txt", "c/c1.txt", "c/c2.txt", "c/sub/c3.txt", "d/d1.txt", "r.txt"] {
            try "x".write(to: workDir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(at: workDir.appendingPathComponent("l2.txt"),
                                  withDestinationURL: workDir.appendingPathComponent("r.txt"))
        try fm.createSymbolicLink(at: workDir.appendingPathComponent("linkc"),
                                  withDestinationURL: workDir.appendingPathComponent("c"))
        let names = try await collectResults(query: "t").map(\.name).sorted()
        XCTAssertEqual(names, ["a1.txt", "b1.txt", "c1.txt", "c2.txt", "c3.txt", "d1.txt", "l2.txt", "r.txt"],
                       "every file plus the matching link; a link to a folder is not descended into")
    }

    func test_SearchRecursively_FindsByName() async throws {
        try createTree()
        let results = try await collectResults(query: "alpha")
        let names = results.map(\.name).sorted()
        XCTAssertEqual(names, ["alpha.log", "alpha.txt"],
                       "Search should return matches in subfolders")
    }

    func test_SearchRecursively_IsCaseInsensitive() async throws {
        try createTree()
        let results = try await collectResults(query: "ALPHA")
        XCTAssertEqual(results.count, 2)
    }

    /// Empty query = match-all: every item in the subtree. The panel sends it when
    /// the query holds only filters (`>5MB`, `kind:`, `text:`), which apply to the
    /// streamed items.
    func test_SearchRecursively_EmptyQuery_StreamsAllItems() async throws {
        try createTree()
        let results = try await collectResults(query: "   ")
        XCTAssertFalse(results.isEmpty,
                       "an empty query must return every item in the subtree in match-all mode")
    }

    /// Hits carry `isRecursiveSearchResult`. It enables "Show in Enclosing Folder"
    /// in the context menu.
    func test_SearchRecursively_FlagsResults_AsRecursive() async throws {
        try createTree()
        let results = try await collectResults(query: "alpha")
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.isRecursiveSearchResult },
                      "All recursive search results must carry isRecursiveSearchResult=true")
    }

    /// Regression: an empty query with extensions streams only items with a matching
    /// extension. A match-all walk filtered afterwards hit the 10 k cap on large
    /// trees before the target file was streamed.
    func test_SearchRecursively_EmptyQuery_WithExtensions_FiltersAtSource() async throws {
        try createTree()
        let results = try await collectResults(query: "", extensions: ["txt"])
        let names = results.map(\.name).sorted()
        XCTAssertEqual(names, ["alpha.txt"],
                       "only .txt files may be returned, all other extensions ignored")
    }

    func test_SearchRecursively_Query_AndExtensions_AndCombined() async throws {
        try createTree()
        let results = try await collectResults(query: "alpha", extensions: ["log"])
        let names = results.map(\.name)
        XCTAssertEqual(names, ["alpha.log"],
                       "Substring + extension must be AND-combined")
    }

    func test_SearchRecursively_MultipleExtensions_OrMatch() async throws {
        try createTree()
        let results = try await collectResults(query: "", extensions: ["txt", "md"])
        let names = results.map(\.name).sorted()
        XCTAssertEqual(names, ["alpha.txt", "delta.md"],
                       "multiple extensions must match as OR")
    }

    func test_SearchRecursively_Extensions_NormalizesDotAndCase() async throws {
        try createTree()
        let results = try await collectResults(query: "", extensions: [".TXT"])
        let names = results.map(\.name)
        XCTAssertEqual(names, ["alpha.txt"],
                       "extensions must tolerate a leading dot and any case")
    }

    // MARK: - Hidden folders

    func test_SearchRecursively_ShowHiddenTrue_FindsHiddenFolderAndItsContents() async throws {
        let hiddenDir = workDir.appendingPathComponent(".secretfolder")
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: hiddenDir.appendingPathComponent("treasure.txt"))

        // Contents of a hidden folder are found …
        let inside = try await collectResults(query: "treasure", showHidden: true)
        XCTAssertEqual(inside.map(\.name), ["treasure.txt"])
        // … and the hidden folder itself as well.
        let folder = try await collectResults(query: "secretfolder", showHidden: true)
        XCTAssertEqual(folder.map(\.name), [".secretfolder"])
    }

    func test_SearchRecursively_ShowHiddenFalse_SkipsHiddenSubtrees() async throws {
        let hiddenDir = workDir.appendingPathComponent(".secretfolder")
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: hiddenDir.appendingPathComponent("treasure.txt"))

        let results = try await collectResults(query: "treasure", showHidden: false)
        XCTAssertTrue(results.isEmpty, "Without showHidden, hidden subtrees stay invisible")
    }

    // MARK: - Engine selection

    func test_ChooseEngine_ShowHiddenForcesFilesystem_EvenInSpotlightScope() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Without showHidden: home subtree → Spotlight (index scope).
        XCTAssertEqual(
            DirectoryLister.chooseEngine(
                explicit: nil, query: "claude", extensions: [],
                showHidden: false, rootURL: home
            ),
            .spotlight
        )
        // With showHidden: filesystem forced — Spotlight's index doesn't contain
        // hidden files / dot-folder contents.
        XCTAssertEqual(
            DirectoryLister.chooseEngine(
                explicit: nil, query: "claude", extensions: [],
                showHidden: true, rootURL: home
            ),
            .filesystem
        )
        // An explicit engine request always wins (for tests and overrides).
        XCTAssertEqual(
            DirectoryLister.chooseEngine(
                explicit: .spotlight, query: "claude", extensions: [],
                showHidden: true, rootURL: home
            ),
            .spotlight
        )
    }

    func test_ChooseEngine_HiddenRoot_ForcesFilesystem_RegardlessOfShowHidden() {
        let hiddenRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects/memory")
        // Even without showHidden, a search started inside a hidden folder must
        // work. Spotlight never indexes dot-subtrees, so it would find nothing.
        XCTAssertEqual(
            DirectoryLister.chooseEngine(
                explicit: nil, query: "MEMORY.md.lock", extensions: [],
                showHidden: false, rootURL: hiddenRoot
            ),
            .filesystem
        )
        XCTAssertTrue(DirectoryLister.rootLiesInHiddenSubtree(hiddenRoot))
        XCTAssertFalse(DirectoryLister.rootLiesInHiddenSubtree(
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        ))
    }

    func test_SearchEngine_PicksSpotlight_ForHomeSubtree() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(DirectoryLister.searchEngine(for: home), .spotlight)
        XCTAssertEqual(DirectoryLister.searchEngine(for: home.appendingPathComponent("Documents")), .spotlight)
        XCTAssertEqual(DirectoryLister.searchEngine(for: home.appendingPathComponent("Downloads/Sub")), .spotlight)
    }

    func test_SearchEngine_PicksSpotlight_ForApplicationsAndLibrary() {
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/Applications")), .spotlight)
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/Applications/Utilities")), .spotlight)
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/Library")), .spotlight)
    }

    func test_SearchEngine_FallsBackToFilesystem_ForNonIndexedPaths() {
        // /tmp is NOT in the default Spotlight scope.
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/tmp")), .filesystem)
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/opt/dev")), .filesystem)
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/private/var/log")), .filesystem)
    }

    /// The scope check is boundary-aware: `/Applications-Backup` is no Spotlight
    /// path just because it starts with `/Applications`.
    func test_SearchEngine_PrefixCheck_IsBoundaryAware() {
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/Applications-Backup")), .filesystem,
                       "a path that is only a string prefix, not a real subtree, must use filesystem")
        XCTAssertEqual(DirectoryLister.searchEngine(for: URL(fileURLWithPath: "/Library-Backup")), .filesystem)
    }

    // MARK: - Hidden-ancestor filter (Spotlight engine)

    func test_IsPathInHiddenSubtree_DirectChild_NotHidden() {
        let root = URL(fileURLWithPath: "/Users/me/Documents")
        XCTAssertFalse(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/report.txt", rootURL: root))
    }

    func test_IsPathInHiddenSubtree_VisibleSubdir_NotHidden() {
        let root = URL(fileURLWithPath: "/Users/me/Documents")
        XCTAssertFalse(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/work/report.txt", rootURL: root))
    }

    /// A file in a hidden ancestor folder (.git/) counts as hidden: Spotlight
    /// delivers such hits too.
    func test_IsPathInHiddenSubtree_HiddenAncestor_IsHidden() {
        let root = URL(fileURLWithPath: "/Users/me/Documents")
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/.git/config", rootURL: root))
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/project/.svn/entries", rootURL: root))
    }

    /// A hidden last component with visible ancestors is not reported by this
    /// check: `makeFileItem` checks the last component separately.
    func test_IsPathInHiddenSubtree_LastComponentHidden_NotByThisCheck() {
        let root = URL(fileURLWithPath: "/Users/me/Documents")
        XCTAssertFalse(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Documents/.DS_Store", rootURL: root))
    }

    /// Path outside the rootURL: defensive → treat as hidden.
    func test_IsPathInHiddenSubtree_OutsideRoot_DefensiveTrue() {
        let root = URL(fileURLWithPath: "/Users/me/Documents")
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(
            "/Users/me/Other/file.txt", rootURL: root))
    }

    // MARK: - Spotlight predicate (crash regression)

    /// Crash regression for "PDF with Kanban in the name" (`query="Kanban"`,
    /// `extensions=["pdf"]`). A programmatically built NSCompoundPredicate tree
    /// crashed NSMetadataQuery in `-[NSCompoundPredicate generateMetadataDescription]`.
    /// The predicate is now built from a format string.
    func test_SpotlightPredicate_QueryAndSingleExtension_DoesNotCrash() {
        let predicate = DirectoryLister.makeSpotlightPredicate(
            query: "Kanban",
            extensions: ["pdf"]
        )
        // Checks the clause text only: both clauses, AND-combined. The crash
        // happened inside NSMetadataQuery, which this test does not run.
        let format = predicate.predicateFormat
        XCTAssertTrue(format.contains("CONTAINS[cd]"))
        XCTAssertTrue(format.contains("ENDSWITH[cd]"))
        XCTAssertTrue(format.contains("AND") || format.contains("&&"),
                     "Predicate must AND-combine substring and extension clauses")
    }

    /// A substring without extensions: name clause only, no extension clause.
    func test_SpotlightPredicate_QueryOnly() {
        let predicate = DirectoryLister.makeSpotlightPredicate(
            query: "Kanban",
            extensions: []
        )
        let format = predicate.predicateFormat
        XCTAssertTrue(format.contains("CONTAINS[cd]"))
        XCTAssertFalse(format.contains("ENDSWITH"),
                       "No extensions → no ENDSWITH clause")
    }

    /// Extensions only, no substring (e.g. a "PDFs" search without a name hint).
    func test_SpotlightPredicate_ExtensionsOnly() {
        let predicate = DirectoryLister.makeSpotlightPredicate(
            query: "",
            extensions: ["pdf"]
        )
        let format = predicate.predicateFormat
        XCTAssertFalse(format.contains("CONTAINS"),
                       "No query → no CONTAINS clause")
        XCTAssertTrue(format.contains("ENDSWITH[cd]"))
    }

    func test_SpotlightPredicate_MultipleExtensions_OrJoined() {
        let predicate = DirectoryLister.makeSpotlightPredicate(
            query: "",
            extensions: ["pdf", "docx", "xls"]
        )
        let format = predicate.predicateFormat
        // 3 ENDSWITH clauses, OR-joined.
        let endswithCount = format.components(separatedBy: "ENDSWITH").count - 1
        XCTAssertEqual(endswithCount, 3)
        XCTAssertTrue(format.contains("OR") || format.contains("||"))
    }

    func test_SpotlightPredicate_AllEmpty_ReturnsMatchAll() {
        let predicate = DirectoryLister.makeSpotlightPredicate(
            query: "",
            extensions: []
        )
        XCTAssertEqual(predicate.predicateFormat, "kMDItemFSName LIKE \"*\"")
    }

    func test_IsPathInHiddenSubtree_SymlinkedRoot_MatchesResolvedSpotlightPath() throws {
        let realRoot = workDir.appendingPathComponent("real-root", isDirectory: true)
        let sub = realRoot.appendingPathComponent("visible", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = sub.appendingPathComponent("report.pdf")
        try Data("x".utf8).write(to: file)
        let linkRoot = workDir.appendingPathComponent("link-root")
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)

        let resolvedHit = file.resolvingSymlinksInPath().path
        XCTAssertFalse(DirectoryLister.isPathInHiddenSubtree(resolvedHit, rootURL: linkRoot),
                       "Spotlight hits under a symlinked search root must not be dropped")
        let hiddenHit = realRoot.appendingPathComponent(".git/config").resolvingSymlinksInPath().path
        XCTAssertTrue(DirectoryLister.isPathInHiddenSubtree(hiddenHit, rootURL: linkRoot))
    }
}


/// A symlink whose name matches the query is a hit. The recursive filesystem
/// search used to `continue` after `skipDescendants()` on symlinks and dropped it.
extension DirectoryListerTests {
    func test_SearchRecursively_YieldsMatchingSymlinkItself() async throws {
        let target = workDir.appendingPathComponent("real-folder")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = workDir.appendingPathComponent("special-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let results = try await collectResults(query: "special-link")

        XCTAssertTrue(results.contains { $0.name == "special-link" },
                      "a symlink with a matching name must appear as a hit")
    }
}
