import XCTest
import AppKit
import SwiftUI
@testable import SudoCommander

/// Unit tests of small, mostly pure components: sorting, tab persistence, the
/// copy/move, upload and cursor planners, the conflict dialog, viewer routing,
/// the column navigator, key mapping and labels.
final class SmokeTests: XCTestCase {

    @MainActor
    func test_NewPlacesCoordinatorNeverReplaysAnOldShortcut() {
        func make(_ token: Int) -> PlacesPopUpButton.Coordinator {
            PlacesPopUpButton(groups: [], openToken: token, onSelect: { _ in }, onConnect: {}, onEject: { _ in }).makeCoordinator()
        }
        let first = make(0)
        XCTAssertFalse(first.takeOpenRequest(0))
        XCTAssertTrue(first.takeOpenRequest(1))
        XCTAssertFalse(first.takeOpenRequest(1))
        let reopened = make(1)
        XCTAssertFalse(reopened.takeOpenRequest(1), "a recreated window must not open the menu by itself")
        XCTAssertTrue(reopened.takeOpenRequest(2))
        XCTAssertFalse(reopened.takeOpenRequest(2))
        XCTAssertFalse(reopened.takeOpenRequest(0))
    }

    /// ⌘F reaches the source editor through a published token the sheet
    /// observes. The sheet reacts to changes only, so every request must change
    /// the token, or the second ⌘F is lost.
    @MainActor
    func test_SourceViewerFindToken_ChangesOnEveryRequest() {
        let model = AppViewModel()
        let first = model.sourceViewerFindToken
        model.requestSourceViewerFind()
        let second = model.sourceViewerFindToken
        model.requestSourceViewerFind()
        XCTAssertNotEqual(first, second, "first request must change the token")
        XCTAssertNotEqual(second, model.sourceViewerFindToken, "every request must change the token")
    }

    /// The help table prints "\\" as the current layout's character for that key —
    /// what the menu shows ("⌘#" on a German keyboard); other keys are untouched.
    func test_KeyboardLayout_DisplaysTheBackslashKeyOfTheCurrentLayout() throws {
        let letterA = try XCTUnwrap(KeyboardLayout.character(forKeyCode: 0), "key code 0 prints a letter on every layout")
        XCTAssertEqual(letterA.count, 1)
        let key = try XCTUnwrap(KeyboardLayout.character(forKeyCode: KeyboardLayout.backslashKeyCode))
        XCTAssertEqual(KeyboardLayout.display("⌘\\"), "⌘" + key)
        XCTAssertEqual(KeyboardLayout.display("⌘⌥\\"), "⌘⌥" + key)
        XCTAssertEqual(KeyboardLayout.display("⌘R"), "⌘R")
    }

    /// F1 opens the keyboard help. ⌘? is not an option: macOS reserves it for
    /// the Help menu, so an app item on ⌘? never fires.
    @MainActor
    func test_HelpKey_OpensHelp() {
        let model = AppViewModel()
        XCTAssertFalse(model.showHelp)
        XCTAssertTrue(model.handleKey(.help), "F1 is a handled key")
        XCTAssertTrue(model.showHelp)
    }

    // MARK: - Tab persistence: wire-format compatibility

    /// A round-trip test cannot detect a schema change: it encodes and decodes
    /// with the same code. This test pins JSON written by a shipped version
    /// (taken from real UserDefaults, anonymized). If it breaks, an update
    /// would silently reset every user's tabs.
    func test_TabsPersistence_DecodesShippedWireFormat() throws {
        // The active tab is the second one, so the test also checks that the
        // persisted activeTabID wins over the first-tab fallback.
        let shipped = """
        {"activeTabID":"24010E3A-71BF-4E0E-947E-8400F6120BAA",\
        "tabs":[{"sortAscending":false,"id":"1CCBC277-2A47-4EBA-B3A8-BA40FBEDE015",\
        "url":"file:///tmp/one","sortKey":"modificationDate"},\
        {"sortAscending":true,"id":"24010E3A-71BF-4E0E-947E-8400F6120BAA",\
        "url":"file:///tmp/two","sortKey":"name"}]}
        """
        let suite = "sc-test-wire-format"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(Data(shipped.utf8), forKey: "k")
        let store = PanelTabsPersistence(defaults: defaults)

        let tabs = store.restoreTabs(for: "k", fallbackURL: URL(fileURLWithPath: "/fallback"))
        XCTAssertEqual(tabs.count, 2, "both tabs from the persisted version")
        XCTAssertEqual(tabs.map(\.url.path), ["/tmp/one", "/tmp/two"])
        XCTAssertEqual(tabs[0].sortKey, .modificationDate)
        XCTAssertFalse(tabs[0].sortAscending)
        XCTAssertEqual(tabs[1].sortKey, .name)
        XCTAssertTrue(tabs[1].sortAscending)
        XCTAssertEqual(store.restoreActiveTabID(for: "k", tabs: tabs),
                       try XCTUnwrap(UUID(uuidString: "24010E3A-71BF-4E0E-947E-8400F6120BAA")))
    }

    /// Tabs saved before the sort fields existed have neither `sortKey` nor
    /// `sortAscending`. `FilePanelTab.init(from:)` decodes them with
    /// `decodeIfPresent` and defaults. With `decode()` these users would
    /// silently lose all their tabs.
    func test_TabsPersistence_DecodesPreSortEraPayload_WithDefaults() throws {
        let preSortEra = """
        {"activeTabID":"1CCBC277-2A47-4EBA-B3A8-BA40FBEDE015",\
        "tabs":[{"id":"1CCBC277-2A47-4EBA-B3A8-BA40FBEDE015",\
        "url":"file:///tmp/old"}]}
        """
        let suite = "sc-test-wire-presort"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(Data(preSortEra.utf8), forKey: "k")

        let tabs = PanelTabsPersistence(defaults: defaults)
            .restoreTabs(for: "k", fallbackURL: URL(fileURLWithPath: "/fallback"))
        XCTAssertEqual(tabs.map(\.url.path), ["/tmp/old"],
                       "a pre-sort tab must decode instead of falling back")
        XCTAssertEqual(tabs[0].sortKey, .name, "missing sortKey → default .name")
        XCTAssertTrue(tabs[0].sortAscending, "missing sortAscending → default true")
    }

    // MARK: - CommanderSortComparator

    private func item(_ name: String, dir: Bool = false, parent: Bool = false,
                      size: Int64? = nil, date: Date? = nil, type: String = "") -> FileItem {
        FileItem(id: "/t/\(name)", url: URL(fileURLWithPath: "/t/\(name)"),
                 name: name, displayName: name,
                 kind: parent ? .parent : (dir ? .directory : .regularFile),
                 size: size, modificationDate: date, typeDescription: type,
                 isHidden: false, isDirectoryLike: dir || parent)
    }

    func test_Sort_ParentAlwaysFirst_EvenDescending() {
        let items = [item("zzz"), item("..", parent: true), item("aaa")]
        for asc in [true, false] {
            let sorted = CommanderSortComparator.sorted(items, key: .name, ascending: asc,
                                                        groupingActive: false, foldersFirst: true)
            XCTAssertTrue(sorted[0].isParentEntry, "“..” must always be at the top (asc=\(asc))")
        }
    }

    func test_Sort_FoldersBeforeFiles_UnlessFlattened() {
        let items = [item("a.txt"), item("Zfolder", dir: true)]
        let grouped = CommanderSortComparator.sorted(items, key: .name, ascending: true,
                                                     groupingActive: false, foldersFirst: true)
        XCTAssertTrue(grouped[0].isDirectoryLike, "folders before files even though Z > a")
        // Recursive search flattens: pure name sort.
        let flat = CommanderSortComparator.sorted(items, key: .name, ascending: true,
                                                  groupingActive: false, foldersFirst: false)
        XCTAssertEqual(flat.map(\.name), ["a.txt", "Zfolder"])
    }

    func test_Sort_SizeAndDate_TiesBreakByName() {
        let d = Date(timeIntervalSince1970: 1000)
        let items = [item("b", size: 5, date: d), item("a", size: 5, date: d), item("c", size: 1, date: nil)]
        let bySize = CommanderSortComparator.sorted(items, key: .size, ascending: true,
                                                    groupingActive: false, foldersFirst: true)
        XCTAssertEqual(bySize.map(\.name), ["c", "a", "b"], "1 < 5; on a tie, a before b")
        let byDate = CommanderSortComparator.sorted(items, key: .modificationDate, ascending: true,
                                                    groupingActive: false, foldersFirst: true)
        XCTAssertEqual(byDate.map(\.name), ["c", "a", "b"], "nil date = distantPast, first")
    }

    func test_Sort_Descending_FlipsOrderButNotStructure() {
        let items = [item("a.txt"), item("b.txt"), item("Folder", dir: true)]
        let desc = CommanderSortComparator.sorted(items, key: .name, ascending: false,
                                                  groupingActive: false, foldersFirst: true)
        XCTAssertEqual(desc.map(\.name), ["Folder", "b.txt", "a.txt"],
                       "descending reverses the names, the folder structurally stays first")
    }

    // MARK: - PanelTabsPersistence

    private func freshDefaults(_ name: String) -> UserDefaults {
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func test_TabsPersistence_RoundTrip_PreservesTabsAndActiveID() {
        let d = freshDefaults("sc-test-tabs-rt")
        let store = PanelTabsPersistence(defaults: d)
        let tabs = [FilePanelTab(url: URL(fileURLWithPath: "/tmp/a")),
                    FilePanelTab(url: URL(fileURLWithPath: "/tmp/b"))]
        store.persistTabs(activeTabID: tabs[1].id, tabs: tabs, key: "k")
        XCTAssertEqual(store.restoreTabs(for: "k", fallbackURL: URL(fileURLWithPath: "/")).map(\.url.path),
                       ["/tmp/a", "/tmp/b"])
        XCTAssertEqual(store.restoreActiveTabID(for: "k", tabs: tabs), tabs[1].id)
    }

    func test_TabsPersistence_CorruptOrMissing_FallsBackToSingleTab() {
        let d = freshDefaults("sc-test-tabs-corrupt")
        let store = PanelTabsPersistence(defaults: d)
        let fallback = URL(fileURLWithPath: "/fallback")
        XCTAssertEqual(store.restoreTabs(for: "missing", fallbackURL: fallback).map(\.url.path),
                       ["/fallback"], "missing key → one fallback tab")
        d.set(Data("broken".utf8), forKey: "corrupt")
        XCTAssertEqual(store.restoreTabs(for: "corrupt", fallbackURL: fallback).map(\.url.path),
                       ["/fallback"], "corrupt payload → one fallback tab")
    }

    func test_TabsPersistence_StaleActiveID_FallsBackToFirstTab() {
        let d = freshDefaults("sc-test-tabs-stale")
        let store = PanelTabsPersistence(defaults: d)
        let persisted = [FilePanelTab(url: URL(fileURLWithPath: "/tmp/x"))]
        store.persistTabs(activeTabID: persisted[0].id, tabs: persisted, key: "k")
        // Restored against DIFFERENT tabs (the IDs no longer exist).
        let current = [FilePanelTab(url: URL(fileURLWithPath: "/tmp/new"))]
        XCTAssertEqual(store.restoreActiveTabID(for: "k", tabs: current), current[0].id)
    }

    func test_SortPersistence_RoundTrip_AndMissing() {
        let d = freshDefaults("sc-test-sort")
        let store = PanelTabsPersistence(defaults: d)
        store.persistSort(sortKey: .size, sortAscending: false, key: "s")
        let restored = store.restoreSort(for: "s")
        XCTAssertEqual(restored?.sortKey, .size)
        XCTAssertEqual(restored?.sortAscending, false)
        XCTAssertNil(store.restoreSort(for: "missing"))
    }

    // MARK: - CopyRoutePlanner

    func test_CopyRoute_AllConstellations() {
        XCTAssertEqual(CopyRoutePlanner.copyRoute(srcIsRemote: false, dstIsRemote: false), .localToLocal)
        XCTAssertEqual(CopyRoutePlanner.copyRoute(srcIsRemote: true, dstIsRemote: true), .serverToServerUnsupported)
        XCTAssertEqual(CopyRoutePlanner.copyRoute(srcIsRemote: false, dstIsRemote: true), .upload)
        XCTAssertEqual(CopyRoutePlanner.copyRoute(srcIsRemote: true, dstIsRemote: false), .download)
    }

    func test_MoveRoute_SameDirectoryWinsOverRemote() {
        // The same folder wins: F6 there means rename, even when both panels
        // are remote.
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: true, itemCount: 1,
                                                  srcIsRemote: true, dstIsRemote: true), .renameSingle)
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: true, itemCount: 3,
                                                  srcIsRemote: false, dstIsRemote: false), .abortSameDirectory)
    }

    func test_MoveRoute_RemoteConstellations() {
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: false, itemCount: 1,
                                                  srcIsRemote: true, dstIsRemote: true), .remoteToRemote)
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: false, itemCount: 1,
                                                  srcIsRemote: true, dstIsRemote: false), .mixedUnsupported)
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: false, itemCount: 1,
                                                  srcIsRemote: false, dstIsRemote: true), .mixedUnsupported)
        XCTAssertEqual(CopyRoutePlanner.moveRoute(sameDirectory: false, itemCount: 2,
                                                  srcIsRemote: false, dstIsRemote: false), .localToLocal)
    }

    // MARK: - RemoteUploadDestinationPlanner

    func test_RemoteUpload_BaseDir_EmptyMeansRoot() {
        XCTAssertEqual(RemoteUploadDestinationPlanner.baseDir(remoteDir: ""), "/")
        XCTAssertEqual(RemoteUploadDestinationPlanner.baseDir(remoteDir: "/srv/www"), "/srv/www")
    }

    func test_RemoteUpload_EmptyDirFallsBackToBase_RootSkipsMkdir() {
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "", singleName: "a.txt",
                                                  baseDir: "/srv", isSingle: true),
            .proceed(dir: "/srv", singleName: "a.txt", needsEnsureDirectory: true))
        // The server root always exists — mkdir -p would fail at the safety guard.
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "/", singleName: nil,
                                                  baseDir: "/", isSingle: false),
            .proceed(dir: "/", singleName: nil, needsEnsureDirectory: false))
    }

    func test_RemoteUpload_RelativePathRejected_NoTildeExpansion() {
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "data/folder", singleName: nil,
                                                  baseDir: "/", isSingle: false),
            .notAbsolute)
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "~/data", singleName: nil,
                                                  baseDir: "/", isSingle: false),
            .notAbsolute, "Remote paths are NOT tilde-expanded locally")
    }

    func test_RemoteUpload_InvalidNames_And_MultiDropsSingleName() {
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "/srv", singleName: "a/b",
                                                  baseDir: "/", isSingle: true),
            .invalidTargetName("a/b"))
        // Multi-selection: a single name is meaningless → nil.
        XCTAssertEqual(
            RemoteUploadDestinationPlanner.decide(dirPath: "/srv", singleName: "x.txt",
                                                  baseDir: "/", isSingle: false),
            .proceed(dir: "/srv", singleName: nil, needsEnsureDirectory: true))
    }

    // MARK: - CursorMovePlanner

    func test_CursorMovePlanner_ListMode_Table() {
        let cases: [(CommanderKey, CursorMove)] = [
            (.up, .delta(-1)), (.down, .delta(1)),
            (.left, .unhandled), (.right, .unhandled),   // list: ←/→ falls through
            (.pageUp, .delta(-15)), (.pageDown, .delta(15)),
            (.home, .first), (.end, .last),
            (.commandUp, .goUp), (.commandDown, .last),
            (.commandLeft, .goBack), (.commandRight, .goForward),
            (.enter, .enter), (.backspace, .goUp),
        ]
        for (key, expected) in cases {
            XCTAssertEqual(CursorMovePlanner.move(for: key, isGrid: false, columns: 5),
                           expected, "list: \(key)")
        }
    }

    /// Page ↑/↓ move by `pageItems`, not by a fixed 15. The caller passes
    /// the visible rows minus one.
    func test_CursorMovePlanner_ListMode_PageFollowsTheVisibleRows() {
        XCTAssertEqual(CursorMovePlanner.move(for: .pageDown, isGrid: false, columns: 1, pageItems: 26), .delta(26))
        XCTAssertEqual(CursorMovePlanner.move(for: .pageUp, isGrid: false, columns: 1, pageItems: 26), .delta(-26))
        XCTAssertEqual(CursorMovePlanner.move(for: .pageDown, isGrid: false, columns: 1, pageItems: 0), .delta(1),
                       "never zero")
        XCTAssertEqual(CursorMovePlanner.move(for: .pageDown, isGrid: true, columns: 8, pageItems: 26), .delta(32),
                       "grid pages stay row-based")
    }

    /// The Page ↑/↓ distance counts the rows that fit completely below the header.
    func test_VisibleRowCount_SubtractsTheHeader_AtLeastOne() {
        XCTAssertEqual(NativeFileTableView.visibleRowCount(clipHeight: 600, headerHeight: 28, rowHeight: 26), 22)
        XCTAssertEqual(NativeFileTableView.visibleRowCount(clipHeight: 600, headerHeight: 28, rowHeight: 24), 23)
        XCTAssertEqual(NativeFileTableView.visibleRowCount(clipHeight: 40, headerHeight: 28, rowHeight: 26), 1)
        XCTAssertEqual(NativeFileTableView.visibleRowCount(clipHeight: 20, headerHeight: 28, rowHeight: 26), 1)
        XCTAssertEqual(NativeFileTableView.visibleRowCount(clipHeight: 0, headerHeight: 0, rowHeight: 24), 1)
    }

    /// Only rows that fit completely below the header count, at the density's
    /// row height. Dividing the whole clip height by the table's unused 24-pt
    /// `rowHeight` made Page ↓ skip rows of the 26-pt list.
    @MainActor
    func test_VisibleRowCount_ListTable_CountsOnlyFullRowsBelowTheHeader() throws {
        var reported: Int?
        let table = NativeFileTableView(
            items: [], density: .comfortable, cursorID: nil, selection: [], folderSizes: [:], isActive: true,
            sortKey: .name, sortAscending: true, onVisibleRowsChange: { reported = $0 },
            onActivate: {}, onCursor: { _ in }, onSelection: { _ in }, onSort: { _ in }, onDoubleClick: {},
            onContextTerminalHere: {}, devTools: [], onContextOpenInTool: { _ in }, onContextRename: {},
            onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {}, onContextDuplicate: {},
            onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {}, onContextCopy: {}, onContextPaste: {},
            onContextDelete: {}, onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
            onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        let coordinator = table.makeCoordinator()
        // Built like makeNSView: header, no intercell spacing, inside a scroll view.
        let tableView = NSTableView()
        tableView.headerView = NSTableHeaderView()
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        scrollView.documentView = tableView
        scrollView.tile()
        coordinator.tableView = tableView
        coordinator.reportVisibleRows(in: scrollView)

        let rows = try XCTUnwrap(reported)
        let header = try XCTUnwrap(tableView.headerView).frame.height
        XCTAssertGreaterThan(header, 0, "precondition: the header has its strip")
        let belowHeader = scrollView.frame.height - header
        let listRow = TableDensity.comfortable.rowHeight
        XCTAssertLessThanOrEqual(CGFloat(rows) * listRow, belowHeader, "every counted row fits below the header")
        XCTAssertGreaterThan(CGFloat(rows + 1) * listRow, belowHeader, "no row that fits is left out")
        withExtendedLifetime(tableView) {}
    }

    /// The function keys the text-field monitor forwards.
    func test_KeyCatcher_FunctionKeys() {
        for code: UInt16 in [122, 120, 99, 118, 96, 97, 98, 100, 109] { XCTAssertTrue(KeyCatcherView.isFunctionKey(code)) }
        for code: UInt16 in [0, 36, 53, 125, 126] { XCTAssertFalse(KeyCatcherView.isFunctionKey(code)) }
    }

    func test_CursorMovePlanner_GridMode_RowArithmetic() {
        // Grid: ↑/↓ move a whole row (the column count), Page ↑/↓ four rows,
        // ←/→ one item.
        XCTAssertEqual(CursorMovePlanner.move(for: .up, isGrid: true, columns: 6), .delta(-6))
        XCTAssertEqual(CursorMovePlanner.move(for: .down, isGrid: true, columns: 6), .delta(6))
        XCTAssertEqual(CursorMovePlanner.move(for: .left, isGrid: true, columns: 6), .delta(-1))
        XCTAssertEqual(CursorMovePlanner.move(for: .right, isGrid: true, columns: 6), .delta(1))
        XCTAssertEqual(CursorMovePlanner.move(for: .pageUp, isGrid: true, columns: 6), .delta(-24))
        XCTAssertEqual(CursorMovePlanner.move(for: .pageDown, isGrid: true, columns: 6), .delta(24))
    }

    func test_CursorMovePlanner_ClampsZeroColumns() {
        // Defensive: 0 columns (empty grid) must not produce 0 deltas.
        XCTAssertEqual(CursorMovePlanner.move(for: .up, isGrid: true, columns: 0), .delta(-1))
        XCTAssertEqual(CursorMovePlanner.move(for: .pageDown, isGrid: true, columns: 0), .delta(4))
    }

    // MARK: - FinderInfoScriptBuilder

    func test_FinderInfoScript_EscapesQuotesAndBackslashes() {
        let source = FinderInfoScriptBuilder.source(forPaths: [#"/tmp/a"b\c.txt"#])
        // \ → \\ and " → \" — the path cannot escape the literal.
        XCTAssertTrue(source.contains(#"POSIX file "/tmp/a\"b\\c.txt""#), source)
        XCTAssertTrue(source.hasPrefix("tell application \"Finder\""))
        XCTAssertTrue(source.hasSuffix("end tell"))
    }

    func test_FinderInfoScript_OneOpenLinePerPath() {
        let source = FinderInfoScriptBuilder.source(forPaths: ["/a", "/b", "/c"])
        let count = source.components(separatedBy: "open information window").count - 1
        XCTAssertEqual(count, 3)
        XCTAssertEqual(source.components(separatedBy: "activate").count - 1, 1)
    }

    // MARK: - CopyMoveDestinationPlanner

    private typealias Planner = CopyMoveDestinationPlanner

    private func decide(dir: String, name: String?,
                        single: Planner.SingleSource? = nil,
                        folders: [Planner.FolderSource] = [],
                        fs: [String: Planner.Probe] = [:]) -> Planner.Decision {
        Planner.decide(dirPath: dir, singleName: name, defaultDirPath: "/default",
                       singleSource: single, folderSources: folders,
                       probe: { fs[$0] ?? .missing })
    }

    func test_Planner_EmptyDir_FallsBackToDefaultAndCreates() {
        let d = decide(dir: "", name: "letter.txt")
        XCTAssertEqual(d, .proceed(dirPath: "/default", singleName: "letter.txt", createDirectory: true))
    }

    func test_Planner_FileSource_RedirectsIntoExistingFolder_KeepsOriginalName() {
        // /target/Folder exists as a folder, so it becomes the destination. The
        // file keeps its source name and never replaces the folder.
        let d = decide(dir: "/target", name: "Folder",
                       single: .init(name: "source.txt", isDirectory: false),
                       fs: ["/target/Folder": .directory])
        XCTAssertEqual(d, .proceed(dirPath: "/target/Folder", singleName: "source.txt", createDirectory: false))
    }

    func test_Planner_FolderSource_NeverRedirects_AvoidsNesting() {
        // A folder source merges into /target/Test. A redirect would nest it as
        // /target/Test/Test.
        let d = decide(dir: "/target", name: "Test",
                       single: .init(name: "Test", isDirectory: true),
                       fs: ["/target/Test": .directory, "/target": .directory])
        XCTAssertEqual(d, .proceed(dirPath: "/target", singleName: "Test", createDirectory: false))
    }

    func test_Planner_InvalidTargetNames_AreRejected() {
        for bad in ["a/b", ".", ".."] {
            XCTAssertEqual(decide(dir: "/target", name: bad), .invalidTargetName(bad),
                           "\(bad) must be rejected")
        }
    }

    func test_Planner_SelfNesting_EqualAndSubpath_Rejected() {
        let src = Planner.FolderSource(name: "Project", standardizedPath: "/a/Project")
        XCTAssertEqual(decide(dir: "/a/Project", name: nil, folders: [src]),
                       .selfNesting(sourceName: "Project"), "destination == source")
        XCTAssertEqual(decide(dir: "/a/Project/deep", name: nil, folders: [src]),
                       .selfNesting(sourceName: "Project"), "Destination below the source")
    }

    func test_Planner_SiblingWithCommonPrefix_IsNotSelfNesting() {
        // A plain `hasPrefix` check would take the sibling /a/Project2 for a
        // subfolder of /a/Project.
        let src = Planner.FolderSource(name: "Project", standardizedPath: "/a/Project")
        XCTAssertEqual(decide(dir: "/a/Project2", name: nil, folders: [src],
                              fs: ["/a/Project2": .directory]),
                       .proceed(dirPath: "/a/Project2", singleName: nil, createDirectory: false))
    }

    func test_Planner_DestinationIsFile_Rejected() {
        XCTAssertEqual(decide(dir: "/target/file.txt", name: nil,
                              fs: ["/target/file.txt": .file]),
                       .destinationIsFile(path: "/target/file.txt"))
    }

    func test_Planner_StandardizesDotDotBeforeChecks() {
        // "/a/b/../c" becomes "/a/c" before the nesting guard and the probe.
        let d = decide(dir: "/a/b/../c", name: nil, fs: ["/a/c": .directory])
        XCTAssertEqual(d, .proceed(dirPath: "/a/c", singleName: nil, createDirectory: false))
    }

    // MARK: - ArchiveNaming

    func test_ArchiveNaming_StripsMultiPartAndSimpleExtensions() {
        let cases: [(String, String)] = [
            ("project.tar.gz", "project"),
            ("Backup.TAR.BZ2", "Backup"),      // case-insensitive, original case is kept
            ("data.tgz", "data"),
            ("archive.zip", "archive"),
            ("logs.gz", "logs"),
            ("readme.txt", "readme"),           // fallback: simple extension
            ("no_extension", "no_extension"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(ArchiveNaming.baseName(URL(fileURLWithPath: "/tmp/\(input)")), expected,
                           "\(input) → \(expected)")
        }
    }

    // MARK: - ConflictPromptPlan

    func test_ConflictPromptPlan_DirOntoDir_WithTrash_IsMergeNonDestructive() {
        let plan = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: true)
        XCTAssertEqual(plan.messageKind, .folderExists)
        XCTAssertEqual(plan.confirmTitle, String(localized: "Merge"))
        XCTAssertFalse(plan.confirmIsDestructive, "a merge never deletes a folder — never style it as destructive")
        XCTAssertFalse(plan.confirmIsDisabled)
        XCTAssertEqual(plan.introParagraphs.count, 1, "only the merge explanation, no warning")
        XCTAssertTrue(plan.keyboardLine.contains(String(localized: "Merge")))
    }

    func test_ConflictPromptPlan_DirOntoDir_NoTrash_AddsIrreversibleWarning() {
        let plan = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: false)
        XCTAssertEqual(plan.introParagraphs.count, 2, "merge explanation + trash warning")
        XCTAssertFalse(plan.confirmIsDestructive, "even without trash, merge stays non-destructive")
    }

    func test_ConflictPromptPlan_FileOntoDir_IsFolderProtected() {
        let plan = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: true, dstHasTrash: true)
        XCTAssertTrue(plan.confirmIsDisabled, "folder protection: a file never replaces a folder")
        XCTAssertFalse(plan.confirmIsDestructive)
        XCTAssertEqual(plan.messageKind, .folderExists)
        XCTAssertEqual(plan.confirmTitle, String(localized: "Overwrite"))
    }

    func test_ConflictPromptPlan_FileOntoFile_NoTrash_IsDestructive() {
        let plan = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: false, dstHasTrash: false)
        XCTAssertTrue(plan.confirmIsDestructive, "permanently replacing a file → style it red")
        XCTAssertFalse(plan.confirmIsDisabled)
        XCTAssertEqual(plan.messageKind, .fileExists)
        XCTAssertEqual(plan.introParagraphs.count, 1, "the no-trash warning")
    }

    func test_ConflictPromptPlan_FileOntoFile_WithTrash_IsPlain() {
        let plan = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: false, dstHasTrash: true)
        XCTAssertFalse(plan.confirmIsDestructive)
        XCTAssertFalse(plan.confirmIsDisabled)
        XCTAssertTrue(plan.introParagraphs.isEmpty, "Normal case: no warning paragraphs")
        XCTAssertTrue(plan.keyboardLine.contains(String(localized: "Overwrite")))
    }

    func test_ConflictPromptPlan_DirOntoFile_ReplacesFile_NotDisabled() {
        // dir→file: the FILE is replaced (allowed) — no folder protection.
        let plan = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: false, dstHasTrash: false)
        XCTAssertFalse(plan.confirmIsDisabled)
        XCTAssertTrue(plan.confirmIsDestructive, "replacing a file without a trash is final")
    }

    func test_ConflictPromptPlan_InformativeText_ExactLayout() {
        // Pins the exact layout: paragraphs, details and keyboard line, one
        // blank line between them, no trailing line break.
        let plan = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: false)
        let details = "D1\nD2"
        // The separators are literal "\n\n", not `joined(separator:)`, so the
        // test does not repeat the production code. The paragraphs use
        // `String(localized:)`, so the test passes in either UI language.
        let expected = String(localized: """
            Folders are merged: files with the same name are replaced — you are asked first where the \
            destination file is newer; everything else (including anything present only in the destination) \
            is preserved.
            """)
            + "\n\n"
            + String(localized: "⚠️ Destination without a Trash: files replaced in the process are gone FOR GOOD.")
            + "\n\n" + details + "\n\n"
            + String(localized: "Keyboard: ↩ Merge · ⌘S Skip · ⌘U Rename · ⎋ Cancel")
        let text = plan.informativeText(details: details)
        XCTAssertEqual(text, expected)
        XCTAssertFalse(text.hasSuffix("\n"), "no trailing line break")
        XCTAssertFalse(text.contains("\n\n\n"), "no double blank line")
    }

    func test_ConflictPromptPlan_InformativeText_PlainCase_HasNoIntro() {
        // Normal case (file→file with Trash): only details + keyboard line.
        let plan = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: false, dstHasTrash: true)
        XCTAssertEqual(plan.informativeText(details: "D"),
                       "D\n\n" + String(localized: "Keyboard: ↩ Overwrite · ⌘S Skip · ⌘U Rename · ⎋ Cancel"))
    }

    func test_ConflictPromptPlan_DetailsText_TwoLinesAndQuestionMarkForMissingDate() {
        let details = ConflictPromptPlan.detailsText(
            srcSize: 1024, srcMtime: Date(timeIntervalSince1970: 0),
            dstSize: 2048, dstMtime: nil)
        XCTAssertEqual(details.components(separatedBy: "\n").count, 2, "exactly two lines")
        XCTAssertTrue(details.contains("?"), "a missing modification date is shown as ?")
    }

    // MARK: - FileViewerRouter

    /// Calls the router with counting closures, so a test can show which
    /// classifiers actually ran.
    private func routeCounting(remote: Bool = false, dir: Bool = false,
                               pdf: Bool = false, text: Bool = false, rich: Bool = false,
                               hasSelection: Bool = true)
        -> (route: ViewerRoute, calls: [String]) {
        var calls: [String] = []
        let route = FileViewerRouter.route(
            hasSelection: hasSelection, isRemote: remote, isDirectoryLike: dir,
            isPDF: { calls.append("pdf"); return pdf },
            isTextLike: { calls.append("text"); return text },
            isRichDocument: { calls.append("rich"); return rich })
        return (route, calls)
    }

    func test_FileViewerRouter_EmptySelection_RoutesNothing() {
        let r = routeCounting(hasSelection: false)
        XCTAssertEqual(r.route, .nothing)
        XCTAssertTrue(r.calls.isEmpty, "with no selection nothing may be classified")
    }

    func test_FileViewerRouter_RemoteFile_Downloads_RemoteDirSkips() {
        XCTAssertEqual(routeCounting(remote: true).route, .remoteDownload)
        XCTAssertEqual(routeCounting(remote: true, dir: true).route, .skipRemoteDirectory)
    }

    func test_FileViewerRouter_PDFWinsOverTextHeuristic() {
        // A "%PDF" header can also pass as text. PDF must still win.
        XCTAssertEqual(routeCounting(pdf: true, text: true).route, .pdfViewer)
    }

    func test_FileViewerRouter_TextAndRichDoc_RouteToBuiltInViewers() {
        XCTAssertEqual(routeCounting(text: true).route, .sourceViewer)
        XCTAssertEqual(routeCounting(rich: true).route, .richDocViewer)
    }

    func test_FileViewerRouter_OtherFilesAndDirectories_UseQuickLook() {
        XCTAssertEqual(routeCounting().route, .quickLookPanel,
                       "unclassified file (image …) → system Quick Look")
        XCTAssertEqual(routeCounting(dir: true, pdf: true).route, .quickLookPanel,
                       "local folder → Quick Look, classifier flags irrelevant")
    }

    /// The classifiers run lazily. `isTextLike` reads up to 4 KB of the file on
    /// the main actor, which must not happen for a PDF, a folder or a remote item.
    func test_FileViewerRouter_ClassifiersAreLazy() {
        XCTAssertEqual(routeCounting(pdf: true, text: true, rich: true).calls, ["pdf"],
                       "PDF matches first → isTextLike/isRichDocument must NOT run")
        XCTAssertEqual(routeCounting(text: true, rich: true).calls, ["pdf", "text"],
                       "after the text hit, isRichDocument must no longer run")
        XCTAssertTrue(routeCounting(remote: true, pdf: true).calls.isEmpty,
                      "Remote items are never classified locally")
        XCTAssertTrue(routeCounting(dir: true, pdf: true).calls.isEmpty,
                      "folders are never classified")
        XCTAssertEqual(routeCounting().calls, ["pdf", "text", "rich"],
                       "only when none matches do all three run")
    }


    // MARK: - Guided tour: steps that describe a visible control must mark it

    /// The column-navigator step must highlight the "Browse folders" button.
    /// Without an anchor the tour dimmed the window and pointed at nothing.
    func test_OnboardingTour_ColumnNavigatorStep_AnchorsTheButton() throws {
        let step = try XCTUnwrap(
            OnboardingTour.steps.first { $0.title == String(localized: "Column Navigator") },
            "tour step \"Column Navigator\" is missing")
        XCTAssertEqual(step.target, .columnNavigator,
                       "the step MUST highlight the button, otherwise the tour points at nothing")
    }

    func test_OnboardingTour_CopilotPointsToToolbarAndTeachesALocalCommand() throws {
        let index = try XCTUnwrap(OnboardingTour.steps.firstIndex { $0.title == String(localized: "Copilot") })
        let step = OnboardingTour.steps[index]
        XCTAssertEqual(OnboardingTour.steps.indices.filter { OnboardingTour.highlightsCopilot(at: $0) }, [index])
        XCTAssertFalse(OnboardingTour.highlightsCopilot(at: nil))
        XCTAssertFalse(OnboardingTour.highlightsCopilot(at: OnboardingTour.steps.count))
        XCTAssertTrue(step.body.contains("⌃⇧P"))
        XCTAssertTrue(step.body.contains("⌘↩"))
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let command = german ? "Markiere alle PDF-Dateien" : "Select all PDF files"
        XCTAssertTrue(step.body.contains(command), step.body)
        XCTAssertEqual(CopilotParser.parse(command), .action(.markMask, "*.PDF"))
    }

    /// Every step marks a target, points at window chrome (title bar or
    /// toolbar), or is centered because it explains shortcuts and menus. The
    /// test pins the counts, so a new step or a lost anchor fails it.
    func test_OnboardingTour_AnchoredStepCount_MatchesExpectation() {
        let anchored = OnboardingTour.steps.filter { $0.target != nil }.count
        let chrome = OnboardingTour.steps.compactMap(\.windowTarget)
        XCTAssertEqual(OnboardingTour.steps.count, 19)
        XCTAssertEqual(anchored, 10, "expected: leftPanel, functionBar, 4× fileList, search, tabBar, columnNavigator, places")
        XCTAssertEqual(chrome, [.titleBar, .viewAndSort, .copilot])
    }
    /// The toolbar sort menu offers every key the columns sort by, Size
    /// included, as the grid's context menu does.
    func test_SortMenu_OffersAllSortKeys() {
        XCTAssertEqual(SortMenu.options.map(\.key), [.name, .modificationDate, .fileType, .size])
    }

    /// Counts header redraw requests. The `needsDisplay` getter of layer-backed
    /// views does not read back reliably.
    private final class HeaderSpy: NSTableHeaderView {
        var redrawRequests = 0
        override var needsDisplay: Bool {
            get { super.needsDisplay }
            set {
                if newValue { redrawRequests += 1 }
                super.needsDisplay = newValue
            }
        }
    }

    /// A new sort key moves the ▲/▼ indicator and asks the header to redraw.
    /// Without that request the header kept showing "Size ▼" after choosing
    /// "Name" in the sort menu.
    func test_SortTitles_MoveIndicatorAndRequestHeaderRedraw() {
        let table = NSTableView()
        let header = HeaderSpy()
        table.headerView = header
        func id(_ raw: String) -> NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(raw) }
        for raw in ["name", "size", "date", "type"] {
            table.addTableColumn(NSTableColumn(identifier: id(raw)))
        }
        let size = String(localized: "Size"), name = String(localized: "Name")
        NativeFileTableView.applySortTitles(to: table, sortKey: .size, ascending: false)
        XCTAssertEqual(table.tableColumn(withIdentifier: id("size"))?.title, "\(size) ▼")

        header.redrawRequests = 0
        NativeFileTableView.applySortTitles(to: table, sortKey: .name, ascending: true)
        XCTAssertEqual(table.tableColumn(withIdentifier: id("name"))?.title, "\(name) ▲")
        XCTAssertEqual(table.tableColumn(withIdentifier: id("size"))?.title, size, "old indicator removed")
        XCTAssertGreaterThan(header.redrawRequests, 0, "header redraw must be requested after the indicator moved")

        header.redrawRequests = 0
        NativeFileTableView.applySortTitles(to: table, sortKey: .name, ascending: true)
        XCTAssertEqual(header.redrawRequests, 0, "unchanged titles cause no redraw")
    }

    /// The copyright line belongs in the standard About panel, not the status
    /// bar. It omits "All rights reserved", which would contradict the MIT
    /// license.
    func test_AboutPanelCopyright_StandardFormat() {
        let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String
        XCTAssertEqual(copyright, "© 2026 hawi42 · MIT License")
    }

    func test_FileItemKind_RawValuesStable() {
        // Nothing persists `FileItem.Kind` today; this only pins the raw values.
        XCTAssertEqual(FileItem.Kind.parent.rawValue, "parent")
        XCTAssertEqual(FileItem.Kind.directory.rawValue, "directory")
        XCTAssertEqual(FileItem.Kind.regularFile.rawValue, "regularFile")
        XCTAssertEqual(FileItem.Kind.symbolicLink.rawValue, "symbolicLink")
        XCTAssertEqual(FileItem.Kind.alias.rawValue, "alias")
        XCTAssertEqual(FileItem.Kind.package.rawValue, "package")
        XCTAssertEqual(FileItem.Kind.other.rawValue, "other")
    }

    func test_PanelSide_OppositeIsInvolution() {
        XCTAssertEqual(PanelSide.left.opposite, .right)
        XCTAssertEqual(PanelSide.right.opposite, .left)
        XCTAssertEqual(PanelSide.left.opposite.opposite, .left)
    }

    func test_ToggleHiddenShortcut_UsesPhysicalPeriodKey() {
        XCTAssertTrue(KeyCatcherView.isToggleHiddenShortcut(
            keyCode: 47,
            modifiers: [.command, .shift]
        ))
        XCTAssertFalse(KeyCatcherView.isToggleHiddenShortcut(
            keyCode: 47,
            modifiers: [.command, .shift, .option]
        ))
        XCTAssertFalse(KeyCatcherView.isToggleHiddenShortcut(
            keyCode: 43,
            modifiers: [.command, .shift]
        ))
    }

    // MARK: - ETA formatting

    func test_OperationProgressBanner_FormatETA_BucketsCorrectly() {
        // The test checks the buckets, not the wording: each second count must
        // pick the right string. It compares with `String(localized:)`, so it
        // passes in either UI language.
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 0), String(localized: "less than a minute"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 30), String(localized: "less than a minute"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 59), String(localized: "less than a minute"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 60), String(localized: "about a minute"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 119), String(localized: "about a minute"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 120), String(localized: "about \(2) minutes"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 1800), String(localized: "about \(30) minutes"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 3599), String(localized: "about \(59) minutes"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 3600), String(localized: "about an hour"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 7199), String(localized: "about an hour"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 7200), String(localized: "about \(2) hours"))
        XCTAssertEqual(OperationProgressBanner.formatETA(seconds: 36000), String(localized: "about \(10) hours"))
    }

    // MARK: - Destination-path dialog: don't nest a folder source inside itself

    @MainActor
    func test_redirectSingleIntoExistingDir_onlyForFileSources() {
        // File source onto an existing folder: redirect into it.
        XCTAssertTrue(CopyMoveDestinationPlanner.redirectSingleIntoExistingDir(
            sourceIsDirectory: false, fullIsExistingDirectory: true))
        // Folder source onto an existing folder: no redirect, it merges (ADR 0003).
        XCTAssertFalse(CopyMoveDestinationPlanner.redirectSingleIntoExistingDir(
            sourceIsDirectory: true, fullIsExistingDirectory: true))
        // No existing folder: nothing to redirect.
        XCTAssertFalse(CopyMoveDestinationPlanner.redirectSingleIntoExistingDir(
            sourceIsDirectory: false, fullIsExistingDirectory: false))
        XCTAssertFalse(CopyMoveDestinationPlanner.redirectSingleIntoExistingDir(
            sourceIsDirectory: true, fullIsExistingDirectory: false))
    }

    // MARK: - Volume eject

    func test_CanEjectLocalVolume_ExternalSSD_True() {
        // External SSD: often not removable, but not internal either.
        XCTAssertTrue(SystemPlacesStore.canEjectLocalVolume(
            isRemovable: false, isInternal: false, isEjectable: false, isRoot: false))
        // USB stick: removable=true.
        XCTAssertTrue(SystemPlacesStore.canEjectLocalVolume(
            isRemovable: true, isInternal: true, isEjectable: false, isRoot: false))
        // Optical/ejectable medium.
        XCTAssertTrue(SystemPlacesStore.canEjectLocalVolume(
            isRemovable: false, isInternal: true, isEjectable: true, isRoot: false))
    }

    func test_CanEjectLocalVolume_InternalAndRoot_False() {
        // Internal disk (e.g. second APFS partition): not ejectable.
        XCTAssertFalse(SystemPlacesStore.canEjectLocalVolume(
            isRemovable: false, isInternal: true, isEjectable: false, isRoot: false))
        // Never the root volume, whatever the flags say.
        XCTAssertFalse(SystemPlacesStore.canEjectLocalVolume(
            isRemovable: true, isInternal: false, isEjectable: true, isRoot: true))
    }

    // MARK: - Progress banner: operation icon/verb language-independent

    /// Icon and verb come from `OperationKind`, not from the localized display
    /// text. Matching on that text broke in English: Delete showed the folder
    /// icon. The test pins the mapping.
    func test_OperationKind_IconSystemName_IsLanguageIndependent() {
        typealias Kind = AppViewModel.OperationKind
        XCTAssertEqual(Kind.delete.iconSystemName, "trash",
                       "Delete MUST show the trash icon — language-independent (core of the bug)")
        XCTAssertEqual(Kind.move.iconSystemName, "folder")
        XCTAssertEqual(Kind.duplicate.iconSystemName, "doc.on.doc")
        XCTAssertEqual(Kind.compare.iconSystemName, "rectangle.on.rectangle.angled")
        XCTAssertEqual(Kind.copy.iconSystemName, "folder.fill")
    }

    func test_OperationKind_IconAndVerb_NonEmpty_ForEveryCase() {
        let all: [AppViewModel.OperationKind] =
            [.copy, .move, .delete, .duplicate, .compare, .compress, .extract, .upload, .download, .checksum]
        for kind in all {
            XCTAssertFalse(kind.iconSystemName.isEmpty, "icon for \(kind) is missing")
            XCTAssertFalse(kind.localizedVerb.isEmpty, "Verb for \(kind) is missing")
        }
    }

    // MARK: - Column navigator: visible entries, folders first

    func test_ColumnBrowser_Entries_DirsFirstThenFiles_HiddenSkipped() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cnav-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Folders come first in natural order, then files: "Aaa.txt" sorts after
        // "Beta". Hidden entries are skipped.
        try fm.createDirectory(at: root.appendingPathComponent("Beta"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("file.txt"))
        try Data("x".utf8).write(to: root.appendingPathComponent("Aaa.txt"))

        let names = ColumnBrowserView.entries(of: root).map(\.lastPathComponent)
        XCTAssertEqual(names, ["alpha", "Beta", "Aaa.txt", "file.txt"],
                       "folders first (naturally sorted), then files; hidden ones skipped")
        XCTAssertTrue(ColumnBrowserView.isDirectory(root.appendingPathComponent("alpha")))
        XCTAssertFalse(ColumnBrowserView.isDirectory(root.appendingPathComponent("file.txt")))
    }

    /// `root` with realdir/inner.txt, linkdir → realdir, filelink → inner.txt and
    /// dangling → a missing path.
    private func columnBrowserLinkFixture() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cnav-link-\(UUID().uuidString)")
        let realdir = root.appendingPathComponent("realdir")
        try fm.createDirectory(at: realdir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: realdir.appendingPathComponent("inner.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("linkdir"), withDestinationURL: realdir)
        try fm.createSymbolicLink(at: root.appendingPathComponent("filelink"),
                                  withDestinationURL: realdir.appendingPathComponent("inner.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("dangling"),
                                  withDestinationURL: root.appendingPathComponent("missing"))
        return root
    }

    /// A link to a folder is a branch: it lists its target's children, and
    /// "Go here" opens that folder, not the parent. `.isDirectoryKey` describes
    /// the link, not its target, so the link read as a leaf.
    func test_ColumnBrowser_FolderLink_IsABranch_ListsItsTarget_AndLandsOnIt() throws {
        let root = try columnBrowserLinkFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let realdir = root.appendingPathComponent("realdir")
        let linkdir = root.appendingPathComponent("linkdir")

        XCTAssertTrue(ColumnBrowserView.isDirectory(linkdir), "a link to a folder is a branch")
        XCTAssertEqual(ColumnBrowserView.entries(of: linkdir).map(\.lastPathComponent), ["inner.txt"],
                       "the link's children are listed through its target")
        XCTAssertEqual(ColumnBrowserView.landingTarget(for: linkdir).resolvingSymlinksInPath().path,
                       realdir.resolvingSymlinksInPath().path, "landing on a folder link opens the folder, not its parent")
        XCTAssertEqual(ColumnBrowserView.entries(of: root).map(\.lastPathComponent),
                       ["linkdir", "realdir", "dangling", "filelink"], "the folder link sorts with the folders")

        for leaf in ["filelink", "dangling"] {
            let url = root.appendingPathComponent(leaf)
            XCTAssertFalse(ColumnBrowserView.isDirectory(url), "\(leaf) stays a leaf")
            XCTAssertEqual(ColumnBrowserView.landingTarget(for: url).path, root.path, "\(leaf) lands on its folder")
        }
        // Unchanged for real items: a folder lands on itself, a file on its folder.
        XCTAssertEqual(ColumnBrowserView.landingTarget(for: realdir).path, realdir.path)
        XCTAssertEqual(ColumnBrowserView.landingTarget(for: realdir.appendingPathComponent("inner.txt")).path, realdir.path)
    }

    /// The browser asks `isLeafItem` on the main thread, so the answer for a
    /// link comes from the background listing. A folder link is a branch with
    /// a chevron; file and dangling links are leaves.
    @MainActor
    func test_ColumnBrowser_Coordinator_FolderLinkIsABranch_FileAndDanglingLinksAreLeaves() async throws {
        let root = try columnBrowserLinkFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let coord = ColumnBrowserView(rootURL: root, onChoose: { _ in }).makeCoordinator()
        coord.rootURL = root
        let browser = NSBrowser()
        var count = coord.browser(browser, numberOfChildrenOfItem: root)
        for _ in 0..<50 where count != 4 {
            try await Task.sleep(nanoseconds: 20_000_000)
            count = coord.browser(browser, numberOfChildrenOfItem: root)
        }
        XCTAssertEqual(count, 4)
        var isLeaf: [String: Bool] = [:]
        for index in 0..<count {
            let child = coord.browser(browser, child: index, ofItem: root)
            isLeaf[(child as? URL)?.lastPathComponent ?? ""] = coord.browser(browser, isLeafItem: child)
        }
        XCTAssertEqual(isLeaf, ["linkdir": false, "realdir": false, "filelink": true, "dangling": true])
    }

    /// The browser takes the proposed size. Without `sizeThatFits`, SwiftUI on
    /// macOS 14 used the browser's fitting size: a 620 × 20 strip in its 320-pt
    /// frame, and "Browse folders" showed no columns.
    func test_ColumnBrowser_SizeThatFits_TakesTheProposal_NotTheFittingSize() {
        XCTAssertEqual(ColumnBrowserView.size(for: ProposedViewSize(width: 620, height: 320)), CGSize(width: 620, height: 320))
        XCTAssertEqual(ColumnBrowserView.size(for: .unspecified), ColumnBrowserView.defaultSize)
        XCTAssertEqual(ColumnBrowserView.size(for: .infinity), ColumnBrowserView.defaultSize)
        XCTAssertEqual(ColumnBrowserView.size(for: .zero), .zero)
        XCTAssertEqual(ColumnBrowserView.size(for: ProposedViewSize(width: 500, height: nil)), CGSize(width: 500, height: 320))
    }

    @MainActor
    func test_ColumnNavigator_HostedBrowser_FillsItsFrame() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cnav-size-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // In a window, as the popover is: SwiftUI creates the representable only when it lays out.
        let hosting = NSHostingView(rootView: ColumnNavigatorView(rootURL: root, onChoose: { _ in }, onCancel: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 20_000_000)
            hosting.layoutSubtreeIfNeeded()
        }

        func browsers(in view: NSView) -> [NSBrowser] {
            (view as? NSBrowser).map { [$0] } ?? view.subviews.flatMap(browsers(in:))
        }
        let browser = try XCTUnwrap(browsers(in: hosting).first, "the popover hosts one NSBrowser")
        // NSBrowser adds its horizontal scroller below the proposed height (342 pt on macOS 26);
        // what must never happen is the collapse to a 20-pt strip seen on macOS 14.
        XCTAssertEqual(browser.frame.width, ColumnBrowserView.defaultSize.width, "the browser takes the proposed width")
        XCTAssertGreaterThanOrEqual(browser.frame.height, ColumnBrowserView.defaultSize.height,
                                    "the browser is not collapsed to its fitting size: \(browser.frame.size)")
    }

    /// The coordinator loads children in the background, so the main thread
    /// never blocks. The item-based delegate methods return the right URLs and
    /// names. Files are leaves, folders branches.
    @MainActor
    func test_ColumnBrowser_Coordinator_LoadsChildrenAsync_AndDelegateMapsURLs() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cnav2-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("Beta"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("z.txt"))

        let view = ColumnBrowserView(rootURL: root, onChoose: { _ in })
        let coord = view.makeCoordinator()
        coord.rootURL = root
        let browser = NSBrowser()

        // First access: async → initially 0 (no synchronous listing), load kicked off.
        XCTAssertEqual(coord.browser(browser, numberOfChildrenOfItem: root), 0)
        XCTAssertFalse(coord.browser(browser, isLeafItem: root), "folder = branch")
        XCTAssertEqual(coord.rootItem(for: browser) as? URL, root)

        // Wait until the background load has filled the cache (2 folders + 1 file).
        var count = 0
        for _ in 0..<50 where count != 3 {
            try await Task.sleep(nanoseconds: 20_000_000)
            count = coord.browser(browser, numberOfChildrenOfItem: root)
        }
        XCTAssertEqual(count, 3, "loaded async: folders first, then file")

        let first = coord.browser(browser, child: 0, ofItem: root)
        XCTAssertEqual(coord.browser(browser, objectValueForItem: first) as? String, "alpha")
        XCTAssertEqual((coord.browser(browser, child: 1, ofItem: root) as? URL)?.lastPathComponent, "Beta")
        XCTAssertEqual((coord.browser(browser, child: 2, ofItem: root) as? URL)?.lastPathComponent, "z.txt")
        XCTAssertTrue(coord.browser(browser, isLeafItem: root.appendingPathComponent("z.txt")))
        XCTAssertFalse(coord.browser(browser, isLeafItem: root.appendingPathComponent("alpha")))

        // Defensive branches: nil item → root; out-of-bounds index → root fallback;
        // empty objectValue for non-URL.
        XCTAssertEqual(coord.browser(browser, numberOfChildrenOfItem: nil), 3)
        XCTAssertEqual(coord.browser(browser, child: 99, ofItem: root) as? URL, root)
        XCTAssertEqual(coord.browser(browser, objectValueForItem: nil) as? String, "")

        // Clear the cache → a renewed access loads asynchronously again (0 at first).
        coord.clearCache()
        XCTAssertEqual(coord.browser(browser, numberOfChildrenOfItem: root), 0)
    }

    /// A click without a selection (fresh browser) reports nil and chooses
    /// nothing. It must not crash.
    @MainActor
    func test_ColumnBrowser_Coordinator_ClickWithoutSelection_IsSafe() {
        var reported: URL? = URL(fileURLWithPath: "/sentinel")
        var chose = false
        let view = ColumnBrowserView(
            rootURL: FileManager.default.temporaryDirectory,
            onSelectionChange: { reported = $0 },
            onChoose: { _ in chose = true }
        )
        let coord = view.makeCoordinator()
        let browser = NSBrowser()
        coord.singleClick(browser)   // no selection → onSelectionChange(nil)
        coord.doubleClick(browser)   // no selection → no onChoose
        XCTAssertNil(reported)
        XCTAssertFalse(chose)
    }
}


/// `volumeAvailableCapacityForImportantUsage` is APFS-only: an exFAT SSD showed
/// "0,00 / 128,03 GB free". Other volumes fall back to the plain capacity.
final class VolumeCapacityReaderTests: XCTestCase {
    func test_Read_RootVolume_HasFreeSpaceAndSaneTotal() throws {
        let cap = try XCTUnwrap(VolumeCapacityReader.read(URL(fileURLWithPath: "/")))
        XCTAssertGreaterThan(cap.free, 0)
        XCTAssertGreaterThanOrEqual(cap.total, cap.free)
    }

    func test_Read_FallsBackToPlainCapacity_OnNonAPFSVolumes() throws {
        // Every mounted non-APFS volume (exFAT, FAT, NTFS, SMB) must report the
        // free space `statfs` reports. Skipped when no such volume is mounted.
        let volumes = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        var checked = 0
        for name in volumes {
            let url = URL(fileURLWithPath: "/Volumes/\(name)")
            guard let values = try? url.resourceValues(forKeys: [.volumeIsRootFileSystemKey, .volumeLocalizedFormatDescriptionKey]),
                  values.volumeIsRootFileSystem == false,
                  let format = values.volumeLocalizedFormatDescription, !format.contains("APFS") else { continue }
            var st = statfs()
            guard statfs(url.path, &st) == 0 else { continue }
            let plainFree = Int64(st.f_bavail) * Int64(st.f_bsize)
            let cap = VolumeCapacityReader.read(url)
            XCTAssertEqual(cap?.free, plainFree, "\(name) (\(format)): displayed value must match the statfs value")
            checked += 1
        }
        if checked == 0 { throw XCTSkip("no non-APFS volume mounted; the fallback is not verified live") }
    }

    func test_UsedPercentString_Clamps() {
        XCTAssertEqual(VolumeCapacityReader.usedPercentString(free: 0, total: 0), "–")
        XCTAssertTrue(VolumeCapacityReader.usedPercentString(free: 50, total: 100).contains("50"))
        XCTAssertTrue(VolumeCapacityReader.usedPercentString(free: 200, total: 100).contains("0"))
    }
}
