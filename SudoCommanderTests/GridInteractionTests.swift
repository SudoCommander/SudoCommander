import XCTest
import AppKit
import UniformTypeIdentifiers
import CoreTransferable
@testable import SudoCommander

@MainActor
extension PanelFeedbackTests {
    func test_ReusedNameCellNeverExposesThePreviousFileBeforeLayout() throws {
        func item(_ name: String, in directory: URL, search: Bool) -> FileItem {
            let url = directory.appendingPathComponent(name)
            return FileItem(id: url.path, url: url, name: name, displayName: name, kind: .regularFile,
                            size: 12, modificationDate: nil, typeDescription: "Text", isHidden: false,
                            isDirectoryLike: false, isRecursiveSearchResult: search)
        }
        let left = try folder("A"), right = try folder("B")
        let cell = NameCellView(frame: NSRect(x: 0, y: 0, width: 92, height: 24))
        let field = try XCTUnwrap(cell.textField)
        cell.configure(item: item("Probe-48.txt", in: left, search: false))
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.toolTip, "Probe-48.txt")
        cell.prepareForReuse()
        cell.configure(item: item("Probe-20.txt", in: left, search: false))
        XCTAssertEqual(field.stringValue, "Probe-20.txt")
        XCTAssertNotEqual(field.accessibilityHelp(), "Probe-48.txt")
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.toolTip, "Probe-20.txt")

        let first = item("same.txt", in: left, search: true)
        let next = item("same.txt", in: right, search: true)
        cell.configure(item: first)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.toolTip, first.url.path)
        cell.prepareForReuse()
        cell.configure(item: next)
        XCTAssertEqual(field.toolTip, next.url.path)
        cell.configure(item: item("same.txt", in: right, search: false))
        XCTAssertNotEqual(field.toolTip, next.url.path)
        XCTAssertNotEqual(field.toolTip, first.url.path)
    }

    func test_ReusedDetailCellClearsPreviousHelpBeforeLayout() throws {
        let cell = TextCellView(frame: NSRect(x: 0, y: 0, width: 68, height: 24))
        let field = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first)
        let previous = "Long document type 48"
        cell.configure(text: previous, alignment: .left, isMuted: true)
        field.toolTip = previous
        cell.prepareForReuse()
        cell.configure(text: "TXT", alignment: .left, isMuted: true)
        XCTAssertEqual(field.stringValue, "TXT")
        XCTAssertNil(field.toolTip)
        XCTAssertNotEqual(field.accessibilityHelp(), previous)
        cell.layoutSubtreeIfNeeded()
        XCTAssertNil(field.toolTip)
    }

    func test_TabReorderOnlyAfterTypedDropAndOnlyInTheOriginalPanel() async throws {
        let model = app(), panel = model.left
        let first = try XCTUnwrap(panel.tabs.first)
        panel.addTab()
        panel.addTab()
        let before = panel.tabs.map(\.id)
        let active = panel.activeTabID
        let provider = first.dragProvider(in: panel.tabDragScope)
        let payload: PanelTabTransfer = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: PanelTabTransfer.self) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(payload.tabID, first.id)
        XCTAssertEqual(payload.panelID, panel.tabDragScope)
        XCTAssertEqual(panel.tabs.map(\.id), before, "being dragged must not persist a new order")
        XCTAssertFalse(PanelTabTransfer.apply([], to: panel, before: nil))
        XCTAssertFalse(PanelTabTransfer.apply([payload], to: model.right, before: nil))
        XCTAssertFalse(PanelTabTransfer.apply([payload], to: panel, before: UUID()))
        XCTAssertEqual(panel.tabs.map(\.id), before)
        XCTAssertTrue(PanelTabTransfer.apply([payload], to: panel, before: nil))
        XCTAssertEqual(panel.tabs.map(\.id), [before[1], before[2], before[0]])
        XCTAssertTrue(PanelTabTransfer.apply([payload], to: panel, before: before[1]))
        XCTAssertEqual(panel.tabs.map(\.id), before)
        XCTAssertEqual(panel.activeTabID, active)
        panel.closeTab(first.id)
        XCTAssertFalse(PanelTabTransfer.apply([payload], to: panel, before: nil))
    }
    private func gridFixtures() async throws -> (AppViewModel, FileItem, FileItem) {
        let model = app()
        let panel = model.left
        for name in ["notes.txt", "fixture.zip"] {
            try Data().write(to: panel.currentURL.appendingPathComponent(name))
        }
        panel.reload()
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "fixture.zip" } && !panel.isLoading }
        return (model, try XCTUnwrap(panel.items.first { $0.name == "notes.txt" }),
                try XCTUnwrap(panel.items.first { $0.name == "fixture.zip" }))
    }

    func test_GridContextParentOffersFolderMenuWithoutClearingMarks() async throws {
        let (model, notes, archive) = try await gridFixtures()
        let panel = model.left
        panel.setCursor(notes.id)
        panel.setSelection([notes.id, archive.id])
        let grid = FilePanelView(side: .left, viewModel: panel).fileGrid(for: model)
        let menu = grid.makeContextNSMenu(for: try XCTUnwrap(panel.items.first(where: \.isParentEntry)))
        XCTAssertNotNil(menu.item(withTitle: String(localized: "Sort By")))
        XCTAssertNil(menu.item(withTitle: String(localized: "Copy Name")))
        XCTAssertNil(menu.item(withTitle: String(localized: "Move to Trash")))
        XCTAssertEqual(panel.cursorID, notes.id)
        XCTAssertEqual(panel.selection, [notes.id, archive.id])
    }

    func test_GridContextBatchDoesNotOfferSingleItemCommands() async throws {
        let (model, notes, archive) = try await gridFixtures()
        let panel = model.left
        let view = FilePanelView(side: .left, viewModel: panel)
        panel.setSelection([notes.id, archive.id])
        let multi = view.fileGrid(for: model).makeContextNSMenu(for: archive)
        XCTAssertFalse(try XCTUnwrap(multi.item(withTitle: String(localized: "Rename"))).isEnabled)
        XCTAssertNil(multi.item(withTitle: String(localized: "Extract")))
        XCTAssertTrue(try XCTUnwrap(multi.item(withTitle: String(localized: "Move to Trash"))).isEnabled)
        panel.setSelection([notes.id])
        let single = view.fileGrid(for: model).makeContextNSMenu(for: archive)
        XCTAssertTrue(try XCTUnwrap(single.item(withTitle: String(localized: "Rename"))).isEnabled)
        XCTAssertNotNil(single.item(withTitle: String(localized: "Extract")))
    }

    func test_GridMenuFromAnotherTabCannotReplaceItsCursorOrMarks() async throws {
        let (model, notes, archive) = try await gridFixtures()
        let panel = model.left
        model.promptOverride = { _, _, _ in nil }
        let grid = FilePanelView(side: .left, viewModel: panel).fileGrid(for: model)
        let menu = grid.makeContextNSMenu(for: archive)
        panel.addTab()
        try await waitUntil(seconds: 3) { !panel.isLoading && panel.items.contains { $0.id == notes.id } }
        panel.setCursor(notes.id)
        panel.setSelection([notes.id])
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Rename")))
        _ = NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        XCTAssertEqual(panel.cursorID, notes.id)
        XCTAssertEqual(panel.selection, [notes.id])
        model.activate(.right)
        let newMenu = try XCTUnwrap(menu.item(withTitle: String(localized: "New"))?.submenu)
        let folder = try XCTUnwrap(newMenu.item(withTitle: String(localized: "Folder")))
        _ = NSApp.sendAction(try XCTUnwrap(folder.action), to: folder.target, from: folder)
        XCTAssertEqual(model.activeSide, .right, "a stale New submenu must not act on a replacement tab")
    }

    func test_GridContextRestoresOnlyOriginalSurvivorsAndNeverSubstitutesAnotherFile() async throws {
        let (model, notes, archive) = try await gridFixtures()
        let panel = model.left
        let thirdURL = panel.currentURL.appendingPathComponent("unrelated.txt")
        try Data().write(to: thirdURL)
        panel.reload()
        try await waitUntil(seconds: 3) { !panel.isLoading && panel.items.contains { $0.name == thirdURL.lastPathComponent } }
        let other = try XCTUnwrap(panel.items.first { $0.name == thirdURL.lastPathComponent })
        panel.setSelection([archive.id, notes.id])
        let grid = FilePanelView(side: .left, viewModel: panel).fileGrid(for: model)
        let folderBefore = panel.currentURL
        try FileManager.default.removeItem(at: notes.url)
        panel.reload()
        try await waitUntil(seconds: 3) { !panel.isLoading && !panel.items.contains { $0.id == notes.id } }
        panel.setSelection([other.id])
        XCTAssertTrue(grid.onPrepareContext(archive.id, [notes.id, archive.id]))
        XCTAssertEqual(panel.cursorID, archive.id)
        XCTAssertEqual(panel.selection, [archive.id])
        panel.setCursor(other.id)
        panel.setSelection([other.id])
        XCTAssertFalse(grid.onPrepareContext(notes.id, [notes.id, archive.id]))
        XCTAssertEqual(panel.cursorID, other.id)
        XCTAssertEqual(panel.selection, [other.id])
        XCTAssertEqual(panel.currentURL, folderBefore)
    }
}

/// Deterministic tests of the tile view logic: grouping (`GridGrouping`) and
/// selection and drag (`GridInteraction`). The click logic mirrors the table.
/// ⌘/⇧-click and drag are hard to reproduce in a UI test.
final class GridInteractionTests: XCTestCase {

    func test_TabTransferIsPrivateAndDoesNotAdvertiseOrAcceptText() {
        let tab = FilePanelTab(url: URL(fileURLWithPath: "/"))
        let provider = tab.dragProvider(in: UUID())
        let kind = "io.github.sudocommander.tab-reorder"
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(kind))
        XCTAssertFalse(provider.hasItemConformingToTypeIdentifier(UTType.text.identifier))
        let foreign = NSItemProvider(object: tab.id.uuidString as NSString)
        XCTAssertFalse(foreign.hasItemConformingToTypeIdentifier(kind))
    }

    func test_BuiltAppDeclaresPrivateTabDropType() throws {
        let types = try XCTUnwrap(Bundle(for: AppDelegate.self).infoDictionary?["UTExportedTypeDeclarations"]
                                   as? [[String: Any]])
        let declaration = try XCTUnwrap(types.first { ($0["UTTypeIdentifier"] as? String) == PanelTabTransfer.contentType.identifier })
        XCTAssertEqual(declaration["UTTypeConformsTo"] as? [String], ["public.data"])
    }

    private func file(_ name: String) -> FileItem {
        FileItem(id: "/tmp/\(name)", url: URL(fileURLWithPath: "/tmp/\(name)"),
                 name: name, displayName: name, kind: .regularFile, size: 1,
                 modificationDate: nil, typeDescription: "txt",
                 isHidden: false, isDirectoryLike: false)
    }

    private func parentItem() -> FileItem {
        FileItem(id: "__parent__", url: URL(fileURLWithPath: "/tmp"),
                 name: "..", displayName: "..", kind: .parent, size: nil,
                 modificationDate: nil, typeDescription: "",
                 isHidden: false, isDirectoryLike: true)
    }

    /// items = [.., a, b, c, d]
    private func makeItems() -> [FileItem] {
        [parentItem(), file("a"), file("b"), file("c"), file("d")]
    }

    private func dir(_ name: String) -> FileItem {
        FileItem(id: "/tmp/\(name)", url: URL(fileURLWithPath: "/tmp/\(name)"),
                 name: name, displayName: name, kind: .directory, size: nil,
                 modificationDate: nil, typeDescription: "Folder",
                 isHidden: false, isDirectoryLike: true)
    }

    // MARK: - Tile grouping ("Use groups")

    func test_GridGrouping_CategoriesByKindAndExtension() {
        // Plural like the other group titles, not "Folder".
        XCTAssertEqual(GridGrouping.group(for: dir("Project")).label, String(localized: "Folders"))
        XCTAssertEqual(GridGrouping.group(for: parentItem()).label, String(localized: "Folders"))
        XCTAssertEqual(GridGrouping.group(for: file("record.pdf")).label, String(localized: "PDF Documents"))
        XCTAssertEqual(GridGrouping.group(for: file("photo.PNG")).label, String(localized: "Images"))
        XCTAssertEqual(GridGrouping.group(for: file("clip.mp4")).label, String(localized: "Movies"))
        XCTAssertEqual(GridGrouping.group(for: file("song.mp3")).label, String(localized: "Audio"))
        XCTAssertEqual(GridGrouping.group(for: file("list.xlsx")).label, String(localized: "Spreadsheets"))
        XCTAssertEqual(GridGrouping.group(for: file("letter.docx")).label, String(localized: "Documents"))
        XCTAssertEqual(GridGrouping.group(for: file("note.md")).label, String(localized: "Documents"))
        // docx/xlsx are technically ZIP — must NOT end up as "Archives".
        XCTAssertEqual(GridGrouping.group(for: file("backup.zip")).label, String(localized: "Archives"))
        XCTAssertNotEqual(GridGrouping.group(for: file("letter.docx")).label, String(localized: "Archives"))
        XCTAssertEqual(GridGrouping.group(for: file("no_extension")).label, String(localized: "Other"))
    }

    func test_GridGrouping_FolderOrderBeforeFiles() {
        XCTAssertLessThan(GridGrouping.group(for: dir("X")).order,
                          GridGrouping.group(for: file("y.pdf")).order)
        XCTAssertLessThan(GridGrouping.group(for: file("a.pdf")).order,
                          GridGrouping.group(for: file("b.unknownxyz")).order)
    }

    // MARK: - Click logic

    func test_PlainClick_SetsCursor_AndClearsSelection() {
        let items = makeItems()
        let r = GridInteraction.clickResult(item: items[2], items: items,
                                            selection: [items[1].id], cursorID: items[1].id,
                                            modifiers: [])
        XCTAssertEqual(r.cursorID, items[2].id)
        XCTAssertEqual(r.selection, [])   // cleared
    }

    func test_PlainClick_EmptySelection_LeavesSelectionUnchanged() {
        let items = makeItems()
        let r = GridInteraction.clickResult(item: items[2], items: items,
                                            selection: [], cursorID: items[1].id,
                                            modifiers: [])
        XCTAssertEqual(r.cursorID, items[2].id)
        XCTAssertNil(r.selection)         // nil = unchanged
    }

    func test_CommandClick_TogglesMark_On() {
        let items = makeItems()
        let r = GridInteraction.clickResult(item: items[2], items: items,
                                            selection: [], cursorID: items[1].id,
                                            modifiers: .command)
        XCTAssertNil(r.cursorID)          // Cursor stays
        XCTAssertEqual(r.selection, [items[2].id])
    }

    func test_CommandClick_TogglesMark_Off() {
        let items = makeItems()
        let r = GridInteraction.clickResult(item: items[2], items: items,
                                            selection: [items[2].id], cursorID: items[1].id,
                                            modifiers: .command)
        XCTAssertNil(r.cursorID)
        XCTAssertEqual(r.selection, [])
    }

    func test_CommandClick_OnParent_OnlyMovesCursor() {
        let items = makeItems()
        let r = GridInteraction.clickResult(item: items[0], items: items,
                                            selection: [items[1].id], cursorID: items[1].id,
                                            modifiers: .command)
        XCTAssertEqual(r.cursorID, items[0].id)
        XCTAssertNil(r.selection)         // Selection remains untouched
    }

    func test_ShiftClick_SelectsRange_FromCursorToItem_ExcludingParent() {
        let items = makeItems()   // .., a, b, c, d
        // Cursor on b (index 2), shift-click on d (index 4) → b, c, d
        let r = GridInteraction.clickResult(item: items[4], items: items,
                                            selection: [], cursorID: items[2].id,
                                            modifiers: .shift)
        XCTAssertEqual(r.cursorID, items[4].id)
        XCTAssertEqual(r.selection, [items[2].id, items[3].id, items[4].id])
    }

    func test_ShiftClick_RangeOverParent_DoesNotMarkParent() {
        let items = makeItems()
        // Cursor on d (index 4), shift-click on ".." (index 0): the range
        // covers "..", which stays unmarked; a…d are marked.
        let r = GridInteraction.clickResult(item: items[0], items: items,
                                            selection: [], cursorID: items[4].id,
                                            modifiers: .shift)
        XCTAssertEqual(r.selection, [items[1].id, items[2].id, items[3].id, items[4].id])
        XCTAssertFalse(r.selection?.contains(items[0].id) ?? true)
    }

    // MARK: - Drag URLs

    func test_DraggableURLs_ItemInSelection_ReturnsAllSelectedNonParent() {
        let items = makeItems()
        let selection: Set<FileItem.ID> = [items[1].id, items[2].id, items[0].id]  // incl. parent
        let urls = GridInteraction.draggableURLs(for: items[2], items: items, selection: selection)
        XCTAssertEqual(Set(urls), [items[1].url, items[2].url])   // Parent excluded
    }

    func test_DraggableURLs_ItemNotInSelection_ReturnsOnlyItem() {
        let items = makeItems()
        let urls = GridInteraction.draggableURLs(for: items[3], items: items, selection: [items[1].id])
        XCTAssertEqual(urls, [items[3].url])
    }

    func test_DraggableURLs_Parent_ReturnsEmpty() {
        let items = makeItems()
        let urls = GridInteraction.draggableURLs(for: items[0], items: items, selection: [])
        XCTAssertTrue(urls.isEmpty)
    }

    func test_DraggableURLs_ExcludesRemoteItems() throws {
        let remoteURL = try XCTUnwrap(URL(string: "sftp://alice@box/var/file.txt"))
        let remote = FileItem(id: remoteURL.absoluteString, url: remoteURL, name: "file.txt",
                              displayName: "file.txt", kind: .regularFile, size: 1,
                              modificationDate: nil, typeDescription: "txt",
                              isHidden: false, isDirectoryLike: false)
        let local = file("local.txt")
        XCTAssertTrue(GridInteraction.draggableURLs(for: remote, items: [remote], selection: []).isEmpty)
        let mixed = GridInteraction.draggableURLs(
            for: local, items: [local, remote], selection: [local.id, remote.id])
        XCTAssertEqual(mixed, [local.url])
    }
}

@MainActor
final class GroupedGridTests: XCTestCase {
    private func fixture(grouped: Bool, mode: FileViewMode = .grid) async throws -> AppViewModel {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("Grid-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("A", isDirectory: true)
        let suite = "Grid-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        for name in ["Atlas", "Bravo", "Charlie", "Delta"] {
            try manager.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let sheets = ["Alpha.csv", "Echo.csv", "Lima.csv", "Zulu.csv"]
        let documents = ["Alpha.html", "Alpha.json", "Alpha.md", "Alpha.rtf", "Alpha.txt"] + (1...15).map { "Bravo\($0).txt" }
        for name in sheets + documents {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: folder, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        let model = AppViewModel(testingLeft: left, right: right, viewMode: mode, gridUseGroups: grouped)
        left.reload()
        try await waitForListing(left, count: 29)
        FilePanelView(side: .left, viewModel: left).fileGrid(for: model).onColumnCountChange(5)
        return model
    }

    private func waitForListing(_ panel: PanelViewModel, count: Int) async throws {
        for _ in 0..<600 {
            if !panel.isLoading, panel.items.count == count { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Expected \(count) entries, got \(panel.items.count)")
        throw CocoaError(.fileReadUnknown)
    }

    private func check(_ model: AppViewModel, from name: String, key: CommanderKey, to expected: String,
                       line: UInt = #line) throws {
        let panel = model.left
        panel.setCursor(try XCTUnwrap(panel.items.first { $0.name == name }).id)
        let marks = panel.selection
        XCTAssertTrue(model.handleKey(key), line: line)
        XCTAssertEqual(panel.cursorItem?.name, expected, line: line)
        XCTAssertEqual(panel.selection, marks, line: line)
    }

    func test_GroupedArrows_KeepColumnAtNewSectionAndClampToShortRow() async throws {
        let model = try await fixture(grouped: true)
        let panel = model.left
        XCTAssertEqual(panel.items[5..<14].map(\.name), ["Alpha.csv", "Echo.csv", "Lima.csv", "Zulu.csv",
                                                        "Alpha.html", "Alpha.json", "Alpha.md", "Alpha.rtf", "Alpha.txt"])
        XCTAssertTrue(panel.selection.isEmpty)
        try check(model, from: "Lima.csv", key: .down, to: "Alpha.md")
        try check(model, from: "Alpha.md", key: .up, to: "Lima.csv")
        panel.setSelection([try XCTUnwrap(panel.items.first { $0.name == "Echo.csv" }).id])
        try check(model, from: "Alpha.txt", key: .up, to: "Zulu.csv")
        try check(model, from: "Delta", key: .down, to: "Zulu.csv")
        try check(model, from: "Alpha.md", key: .down, to: "Bravo3.txt")
        try check(model, from: "Lima.csv", key: .left, to: "Echo.csv")
        try check(model, from: "Lima.csv", key: .right, to: "Zulu.csv")
        model.showHelp = true
        XCTAssertFalse(model.handleKey(.down))
        XCTAssertEqual(panel.cursorItem?.name, "Zulu.csv")
    }

    func test_GroupedArrows_UseCurrentWidthWithoutSkippingShortRows() async throws {
        let model = try await fixture(grouped: true)
        let grid = FilePanelView(side: .left, viewModel: model.left).fileGrid(for: model)
        grid.onColumnCountChange(3)
        try check(model, from: "Lima.csv", key: .down, to: "Zulu.csv")
        try check(model, from: "Zulu.csv", key: .down, to: "Alpha.html")
        try check(model, from: "Alpha.md", key: .up, to: "Zulu.csv")
        grid.onColumnCountChange(1)
        try check(model, from: "Lima.csv", key: .down, to: "Zulu.csv")
        try check(model, from: "Alpha.html", key: .up, to: "Zulu.csv")
        grid.onColumnCountChange(5)
        try check(model, from: "Lima.csv", key: .down, to: "Alpha.md")
    }

    func test_GroupedArrows_VisitEachSingleTileSectionAfterReload() async throws {
        let model = try await fixture(grouped: true)
        let panel = model.left
        for name in ["only.pdf", "only.png"] {
            try Data().write(to: panel.currentURL.appendingPathComponent(name))
        }
        panel.reload()
        try await waitForListing(panel, count: 31)
        let grid = FilePanelView(side: .left, viewModel: panel).fileGrid(for: model)
        XCTAssertEqual(grid.sections.map { $0.items.count }, [5, 1, 1, 4, 20])
        try check(model, from: "Delta", key: .down, to: "only.pdf")
        try check(model, from: "only.pdf", key: .down, to: "only.png")
        try check(model, from: "Lima.csv", key: .up, to: "only.png")
        try check(model, from: "only.png", key: .up, to: "only.pdf")
    }

    func test_ListIgnoresGridWidthAndFlatGridKeepsLinearSteps() async throws {
        for mode in [FileViewMode.standard, .list] {
            let model = try await fixture(grouped: true, mode: mode)
            try check(model, from: "Atlas", key: .down, to: "Bravo")
            try check(model, from: "Bravo", key: .up, to: "Atlas")
            XCTAssertFalse(model.handleKey(.left))
            XCTAssertFalse(model.handleKey(.right))
        }
        let model = try await fixture(grouped: false)
        try check(model, from: "Atlas", key: .down, to: model.left.items[6].name)
        try check(model, from: model.left.items[6].name, key: .up, to: "Atlas")
    }

    func test_GridWidth_SurvivesFolderRoundTripAndSameWidthTabSwitch() async throws {
        for grouped in [true, false] {
            let model = try await fixture(grouped: grouped)
            let panel = model.left
            XCTAssertTrue(model.handleKey(.commandUp))
            try await waitForListing(panel, count: 2)
            let folder = try XCTUnwrap(panel.items.first { $0.name == "A" && $0.isDirectoryLike })
            panel.setCursor(folder.id)
            panel.enter(openExternally: { _ in XCTFail("Expected navigation within the fixture") })
            try await waitForListing(panel, count: 29)
            XCTAssertTrue(panel.cursorItem?.isParentEntry == true)
            XCTAssertEqual(panel.gridColumnCount, 5)
            XCTAssertTrue(model.handleKey(.down))
            XCTAssertEqual(panel.cursorItem?.name, "Alpha.csv")
            let first = panel.activeTabID
            panel.addTab()
            try await waitForListing(panel, count: 29)
            XCTAssertEqual(panel.gridColumnCount, 5)
            FilePanelView(side: .left, viewModel: panel).fileGrid(for: model).onColumnCountChange(3)
            panel.switchToTab(first)
            try await waitForListing(panel, count: 29)
            XCTAssertEqual(panel.gridColumnCount, 3)
            try check(model, from: "..", key: .down, to: "Charlie")
        }
    }
}
