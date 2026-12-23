import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Row density of the file table.
///
/// `.standard` is the compact Norton-Commander table with 24-pt rows.
/// `.comfortable` is the Finder-like list: 26-pt rows, 1-pt larger fonts and
/// alternating row bands. Both use 16-pt icons, the same columns and the same logic.
enum TableDensity {
    case standard
    case comfortable

    var rowHeight: CGFloat { self == .standard ? 24 : 26 }
    var iconSize: CGFloat { self == .standard ? 16 : 16 }
    /// Font size of the Name column.
    ///
    /// The list uses about 14 pt, like the Finder's list view: airier than the
    /// dense table, but not oversized.
    var nameFontSize: CGFloat {
        self == .standard ? NSFont.systemFontSize : NSFont.systemFontSize + 1
    }
    /// Font size of the detail columns (Size, Date Modified, Kind).
    var detailFontSize: CGFloat {
        self == .standard ? NSFont.smallSystemFontSize : NSFont.systemFontSize - 1
    }
}

/// The panel's file list: a `CommanderTableView` in a scroll view.
///
/// Cursor and marks come from the `PanelViewModel` and go back through the
/// callbacks. Keyboard input stays with `KeyEventCatcher`; the table refuses
/// first responder. Column widths and order are stored per density in
/// `ColumnLayoutStore`.
struct NativeFileTableView: NSViewRepresentable {
    let items: [FileItem]
    /// Row density (standard table vs. larger Finder list).
    var density: TableDensity = .standard
    /// Increasing token: when it rises, the table resets column widths and order.
    ///
    /// The reset restores the saved user default, else the factory layout
    /// ("Default View (Reset Columns)"). Both panel tables share the token.
    var columnResetToken: Int = 0
    /// Increasing token: when it rises, the active panel saves its column layout.
    ///
    /// Order and widths become the user default ("Save Current View").
    var columnSaveToken: Int = 0

    /// Factory column widths, used on first creation and on reset.
    static let defaultColumnWidths: [String: CGFloat] = [
        "name": 419, "size": 86, "date": 150, "type": 165
    ]

    /// Column-layout scope of this table: Standard and List each keep their own widths and order.
    var layoutScope: ColumnLayoutScope { density == .standard ? .standard : .list }
    var layoutStore: ColumnLayoutStore { ColumnLayoutStore.store(for: layoutScope) }
    let cursorID: FileItem.ID?
    let selection: Set<FileItem.ID>
    let folderSizes: [FileItem.ID: FolderSizeState]
    /// Per-item status from the last directory comparison; empty without one.
    ///
    /// `NameCellView` shows a colored dot left of the icon for each difference.
    var compareStatus: [FileItem.ID: CompareStatus] = [:]
    /// Generation token of `compareStatus`.
    ///
    /// The coordinator compares this `UInt64` instead of the whole dictionary
    /// (O(1) instead of O(n)).
    var compareStateGeneration: UInt64 = 0
    let isActive: Bool
    let sortKey: PanelSortKey
    let sortAscending: Bool
    /// Whether the panel shows the inside of an archive. There it only navigates
    /// and copies out (F5), so the context menus disable every other command.
    var isInArchive = false
    /// Whether the panel shows a remote SSH/SFTP folder. Local-only commands
    /// are disabled and delete is labelled "Delete" instead of "Move to Trash".
    var isRemote = false
    /// Reports how many rows fit into the table (Page ↑/↓ size).
    var onVisibleRowsChange: ((Int) -> Void)?
    let onActivate: () -> Void
    let onCursor: (FileItem.ID) -> Void
    let onSelection: (Set<FileItem.ID>) -> Void
    let onSort: (PanelSortKey) -> Void
    let onDoubleClick: () -> Void
    let onContextTerminalHere: () -> Void
    /// "Open in …": installed dev tools (dynamic, see DevToolCatalog).
    let devTools: [DevToolMenuEntry]
    let onContextOpenInTool: (String) -> Void
    let onContextRename: () -> Void
    let onContextCopyName: () -> Void
    let onContextCopyNameAndPath: () -> Void
    let onContextRevealInFolder: () -> Void
    let onContextDuplicate: () -> Void
    let onContextRevealInFinder: () -> Void
    let onContextGetInfo: () -> Void
    let onContextCut: () -> Void
    let onContextCopy: () -> Void
    let onContextPaste: () -> Void
    let onContextDelete: () -> Void
    let onContextPackArchive: () -> Void
    let onContextExtractArchive: () -> Void
    /// "New ▸": new folder + file templates (Text/Word/GoogleDoc/Weblink).
    let onContextNewFolder: () -> Void
    let onContextNewFile: (FileTemplate) -> Void
    /// (files, folder row they were dropped on or nil, ⌘ move requested).
    let onDropFiles: ([URL], URL?, Bool) -> Void

    /// The marked items, or else the cursor item; never "..".
    var selectedOrCursorContextItems: [FileItem] {
        let selectedItems = items.filter { selection.contains($0.id) && !$0.isParentEntry }
        if !selectedItems.isEmpty { return selectedItems }
        guard let cursorID, let item = items.first(where: { $0.id == cursorID }), !item.isParentEntry else { return [] }
        return [item]
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let tableView = CommanderTableView()
        tableView.headerView = NSTableHeaderView()
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        // `.custom`, not `.small`: with `.small`, NSTableView forces the
        // standard font size onto the cell's `textField` (our `nameField`) and
        // overrides the larger font of the List density.
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        // All keyboard input is owned by KeyEventCatcher. Refusing first
        // responder keeps shortcuts like Cmd+A on the commander path instead
        // of NSTableView's native selectAll:. Mouse selection is unaffected.
        tableView.refusesFirstResponder = true
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.doubleClicked(_:))
        let menu = NSMenu()
        menu.delegate = context.coordinator
        menu.autoenablesItems = false
        tableView.menu = menu

        tableView.addTableColumn(Self.makeColumn(
            identifier: .nameColumn, title: String(localized: "Name"),
            defaultWidth: Self.defaultColumnWidths["name"] ?? 419,
            minWidth: 72, maxWidth: 1200, store: layoutStore))
        tableView.addTableColumn(Self.makeColumn(
            identifier: .sizeColumn, title: String(localized: "Size"),
            defaultWidth: Self.defaultColumnWidths["size"] ?? 86,
            minWidth: 52, maxWidth: 260, store: layoutStore))
        tableView.addTableColumn(Self.makeColumn(
            identifier: .dateColumn, title: String(localized: "Date Modified"),
            defaultWidth: Self.defaultColumnWidths["date"] ?? 150,
            minWidth: 110, maxWidth: 360, store: layoutStore))
        tableView.addTableColumn(Self.makeColumn(
            identifier: .typeColumn, title: String(localized: "Kind"),
            defaultWidth: Self.defaultColumnWidths["type"] ?? 165,
            minWidth: 80, maxWidth: 320, store: layoutStore))

        context.coordinator.tableView = tableView
        tableView.onRowMouseDown = { [weak coordinator = context.coordinator] row, modifiers, clickCount in
            coordinator?.handleRowMouseDown(row: row, modifiers: modifiers, clickCount: clickCount)
        }
        tableView.onBeginRowDrag = { [weak coordinator = context.coordinator] row, event in
            coordinator?.beginRowDrag(row: row, event: event)
        }
        tableView.onDropFiles = { [weak coordinator = context.coordinator] urls, folder, move in
            coordinator?.parent.onDropFiles(urls, folder, move)
        }
        tableView.dropFolderForRow = { [weak coordinator = context.coordinator] row in
            guard let items = coordinator?.parent.items, row >= 0, row < items.count else { return nil }
            let item = items[row]
            return item.isDirectoryLike && !item.isParentEntry && item.url.isFileURL ? item.url : nil
        }
        tableView.registerForDraggedTypes([.fileURL])
        context.coordinator.restoreColumnLayout()
        context.coordinator.updateColumnTitles()

        let scrollView = NSScrollView()
        // Standard clip view; for the header geometry see `reportVisibleRows(in:)`.
        // Width-fitted columns and the disabled horizontal scroller and
        // elasticity prevent horizontal drift; `resetHorizontalClipOffset(in:)`
        // is the backstop.
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.scrollViewFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: scrollView
        )
        context.coordinator.observeVisibleWidth(of: scrollView)
        DispatchQueue.main.async {
            context.coordinator.fitColumnsToVisibleWidth(in: scrollView)
            context.coordinator.reportVisibleRows(in: scrollView)
        }
        return scrollView
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator, name: NSView.frameDidChangeNotification, object: scrollView)
        coordinator.stopObservingVisibleWidth(of: scrollView)
        // A density switch (`.id(density)`) tears the old table down. Detach
        // delegate and data source, so a late resize or move notification
        // (also from an already enqueued fit) saves no widths after the teardown.
        if let tableView = coordinator.tableView {
            tableView.delegate = nil
            tableView.dataSource = nil
        }
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.tableView != nil else { return }
        context.coordinator.applyDensityIfChanged()
        context.coordinator.applyColumnSaveIfNeeded()
        context.coordinator.applyColumnResetIfNeeded()
        context.coordinator.updateColumnTitles()
        // Column widths are not refit on every SwiftUI update; row clicks
        // would otherwise change the column layout. Fitting runs on the
        // initial layout, on a frame change of the scroll view or its clip
        // view, and on a column reset.
        let itemsChanged = context.coordinator.reloadIfItemsChanged()
        context.coordinator.syncSelectionFromModel()
        context.coordinator.scrollCursorIntoViewIfNeeded(itemsChanged: itemsChanged)
    }

    private static func makeColumn(identifier: NSUserInterfaceItemIdentifier, title: String, defaultWidth: CGFloat, minWidth: CGFloat, maxWidth: CGFloat, store: ColumnLayoutStore) -> NSTableColumn {
        let column = NSTableColumn(identifier: identifier)
        column.title = title
        column.width = store.width(for: identifier.rawValue, defaultWidth: defaultWidth)
        column.minWidth = minWidth
        column.maxWidth = maxWidth
        column.resizingMask = .userResizingMask
        return column
    }

    /// Sets the column titles, with ▲/▼ on the sorted column.
    ///
    /// Setting `NSTableColumn.title` alone does not reliably redraw the header:
    /// after a sort from the ↑↓ menu the old indicator could stay visible. So
    /// the header is redrawn when a title changed.
    static func applySortTitles(to tableView: NSTableView, sortKey: PanelSortKey, ascending: Bool) {
        let columns: [NSUserInterfaceItemIdentifier: (PanelSortKey, String)] = [
            .nameColumn: (.name, String(localized: "Name")),
            .sizeColumn: (.size, String(localized: "Size")),
            .dateColumn: (.modificationDate, String(localized: "Date Modified")),
            .typeColumn: (.fileType, String(localized: "Kind"))
        ]
        var changed = false
        for column in tableView.tableColumns {
            guard let (key, name) = columns[column.identifier] else { continue }
            let title = key == sortKey ? "\(name) \(ascending ? "▲" : "▼")" : name
            if column.title != title {
                column.title = title
                changed = true
            }
        }
        if changed { tableView.headerView?.needsDisplay = true }
    }

    // MARK: - "Open with": one entry per app, not per on-disk copy

    /// Collapses copies of the same app (same bundle identifier) into one "Open With" entry.
    ///
    /// Example: a build product next to the installed copy in /Applications.
    /// Bundles without a readable identifier keep their own entry, keyed by path.
    ///
    /// Preference within a group: the file's default app, then a system
    /// location (/Applications, /System/…), then the shortest path. The input
    /// is sorted first, so the result never depends on `Set` iteration order.
    static func preferredAppCopies(from urls: [URL], defaultApp: URL?) -> [URL] {
        var chosen: [String: URL] = [:]
        var order: [String] = []
        for url in urls.sorted(by: { $0.path < $1.path }) {
            let key = Bundle(url: url)?.bundleIdentifier ?? url.standardizedFileURL.path
            if let existing = chosen[key] {
                chosen[key] = betterAppCopy(existing, url, defaultApp: defaultApp)
            } else {
                chosen[key] = url
                order.append(key)
            }
        }
        return order.compactMap { chosen[$0] }
    }

    private static func betterAppCopy(_ lhs: URL, _ rhs: URL, defaultApp: URL?) -> URL {
        if let defaultApp {
            if lhs.standardizedFileURL == defaultApp { return lhs }
            if rhs.standardizedFileURL == defaultApp { return rhs }
        }
        let lhsSystem = isSystemAppLocation(lhs), rhsSystem = isSystemAppLocation(rhs)
        if lhsSystem != rhsSystem { return lhsSystem ? lhs : rhs }
        return lhs.path.count <= rhs.path.count ? lhs : rhs
    }

    private static func isSystemAppLocation(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path.hasPrefix("/Applications/")
            || path.hasPrefix("/System/Applications/")
            || path.hasPrefix("/System/Library/CoreServices/")
    }

    // MARK: - Coordinator

    /// Data source, delegate and menu delegate of the table.
    ///
    /// It turns the model state into rows and cells. It forwards clicks, drags,
    /// sorting and column changes to the parent's callbacks.
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: NativeFileTableView
        weak var tableView: NSTableView?
        var isSyncingSelection = false
        private var isRestoringColumnLayout = false
        private var lastReloadedItems: [FileItem] = []
        private var lastFolderSizes: [FileItem.ID: FolderSizeState] = [:]
        /// Row density of the last update; `nil` before the first one (see `applyDensityIfChanged()`).
        private var lastDensity: TableDensity?
        /// Last processed column-reset token.
        ///
        /// When the parent's token rises, widths and order are reset.
        private var lastColumnResetToken = 0
        /// Last processed "Save Current View" token.
        private var lastColumnSaveToken = 0
        /// Compare-status generation the table was last rendered with.
        ///
        /// Comparing it is O(1), unlike comparing a dictionary with 10,000 entries.
        private var lastCompareStateGeneration: UInt64 = 0
        /// Cursor ID last scrolled into view; prevents unrelated SwiftUI re-renders
        /// from yanking the user's manual scroll position back to the cursor row.
        private var lastScrolledCursorID: FileItem.ID?

        init(_ parent: NativeFileTableView) {
            self.parent = parent
            self.lastColumnSaveToken = parent.columnSaveToken
            // A new table starts up to date: the current tokens count as seen.
            // Otherwise a table created after a reset (e.g. tiles → table)
            // would reset again on its first update and overwrite widths
            // adjusted since.
            self.lastColumnResetToken = parent.columnResetToken
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.items.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            parent.density.rowHeight
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rowView = tableView.makeView(withIdentifier: .rowView, owner: self) as? CommanderRowView ?? CommanderRowView()
            rowView.identifier = .rowView
            configure(rowView: rowView, for: row)
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < parent.items.count, let tableColumn else { return nil }
            let item = parent.items[row]
            let identifier = tableColumn.identifier

            if identifier == .nameColumn {
                let cell = tableView.makeView(withIdentifier: .nameCell, owner: self) as? NameCellView ?? NameCellView()
                cell.identifier = .nameCell
                cell.configure(item: item,
                               compareStatus: parent.compareStatus[item.id],
                               iconSize: parent.density.iconSize,
                               nameFontSize: parent.density.nameFontSize,
                               isMarked: parent.selection.contains(item.id))
                return cell
            }

            let cellIdentifier: NSUserInterfaceItemIdentifier
            let cellText: String
            let cellAlignment: NSTextAlignment
            switch identifier {
            case .sizeColumn:
                cellIdentifier = .sizeCell
                cellText = sizeText(for: item)
                cellAlignment = .right
            case .typeColumn:
                cellIdentifier = .typeCell
                cellText = item.typeDescription
                cellAlignment = .left
            default:
                cellIdentifier = .dateCell
                cellText = item.modificationDescription
                cellAlignment = .left
            }
            let cell = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as? TextCellView ?? TextCellView()
            cell.identifier = cellIdentifier
            cell.configure(text: cellText, alignment: cellAlignment, isMuted: true,
                           fontSize: parent.density.detailFontSize)
            cell.toolTip = identifier == .sizeColumn ? item.sizeTooltip(folderState: parent.folderSizes[item.id]) : nil
            return cell
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            if tableColumn.identifier == .nameColumn {
                parent.onActivate()
                parent.onSort(.name)
            } else if tableColumn.identifier == .sizeColumn {
                parent.onActivate()
                parent.onSort(.size)
            } else if tableColumn.identifier == .dateColumn {
                parent.onActivate()
                parent.onSort(.modificationDate)
            } else if tableColumn.identifier == .typeColumn {
                parent.onActivate()
                parent.onSort(.fileType)
            }
        }
        /// Handles every left click that `CommanderTableView` forwards.
        ///
        /// Cursor and marks are set only here, so the result does not depend on
        /// NSTableView's native selection, shift-click anchor or notification timing.
        func handleRowMouseDown(row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int) {
            parent.onActivate()
            guard row >= 0, row < parent.items.count else { return }
            let item = parent.items[row]

            // Double-click opens the item (enter folder / open file).
            if clickCount >= 2 {
                parent.onCursor(item.id)
                parent.onDoubleClick()
                return
            }

            // Shift-click marks the contiguous range from the current cursor to
            // the clicked row, added to the existing marks.
            if modifiers.contains(.shift) {
                let anchorRow = parent.cursorID
                    .flatMap { id in parent.items.firstIndex { $0.id == id } } ?? row
                var ids = parent.selection
                for index in min(anchorRow, row)...max(anchorRow, row) {
                    let rangeItem = parent.items[index]
                    if !rangeItem.isParentEntry { ids.insert(rangeItem.id) }
                }
                parent.onCursor(item.id)
                parent.onSelection(ids)
                return
            }

            // Cmd-click toggles the clicked row's mark; the cursor stays put so
            // the toggled mark stays visible.
            if modifiers.contains(.command) {
                guard !item.isParentEntry else {
                    parent.onCursor(item.id)
                    return
                }
                var ids = parent.selection
                if ids.contains(item.id) {
                    ids.remove(item.id)
                } else {
                    ids.insert(item.id)
                }
                parent.onSelection(ids)
                return
            }

            // Plain click moves the cursor and clears every existing mark.
            parent.onCursor(item.id)
            if !parent.selection.isEmpty {
                parent.onSelection([])
            }
        }

        /// Starts a file drag for the pressed row — the whole marked set if the
        /// row belongs to it, otherwise just that row.
        func beginRowDrag(row: Int, event: NSEvent) {
            guard let commanderTable = tableView as? CommanderTableView,
                  row >= 0, row < parent.items.count else { return }
            let pressedItem = parent.items[row]
            guard !pressedItem.isParentEntry else { return }
            // Archive and remote entries have virtual/sftp URLs; dragging them
            // out would export unusable URLs. Use F5 to copy out/download instead.
            guard !pressedItem.isArchiveEntry, !pressedItem.isRemote else { return }

            let draggedItems: [FileItem]
            if parent.selection.contains(pressedItem.id) {
                draggedItems = parent.items.filter {
                    parent.selection.contains($0.id) && !$0.isParentEntry && !$0.isArchiveEntry && !$0.isRemote
                }
            } else {
                draggedItems = [pressedItem]
            }
            guard !draggedItems.isEmpty else { return }

            let draggingItems: [NSDraggingItem] = draggedItems.map { item in
                let dragItem = NSDraggingItem(pasteboardWriter: item.url as NSURL)
                let rowIndex = parent.items.firstIndex { $0.id == item.id } ?? row
                let rowRect = commanderTable.rect(ofRow: rowIndex)
                let imageRect = NSRect(x: rowRect.minX + 8, y: rowRect.midY - 8, width: 16, height: 16)
                dragItem.setDraggingFrame(imageRect, contents: item.systemIcon)
                return dragItem
            }
            parent.onActivate()
            commanderTable.beginDraggingSession(with: draggingItems, event: event, source: commanderTable)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard !isRestoringColumnLayout,
                  let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
            parent.layoutStore.saveWidth(column.width, for: column.identifier.rawValue)
        }

        func tableViewColumnDidMove(_ notification: Notification) {
            guard !isRestoringColumnLayout, let tableView else { return }
            parent.layoutStore.saveOrder(tableView.tableColumns.map { $0.identifier.rawValue })
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard row >= 0, row < parent.items.count else { return }
            parent.onActivate()
            parent.onCursor(parent.items[row].id)
            parent.onDoubleClick()
        }

        /// Local URLs of the context selection, set when the menu is built.
        ///
        /// The "Open With" handlers use them, because `clickedRow` may no longer
        /// be valid in the submenu.
        var contextLocalFileURLs: [URL] = []
        /// Item ID right-clicked when `menuNeedsUpdate` ran, so actions still target
        /// the same entry even if a background reload shifts row indices while the menu is open.
        var contextClickedItemID: FileItem.ID?
        /// Multi-selection snapshotted when `menuNeedsUpdate` ran (`nil` for a single-item context menu).
        var contextSelectedIDs: Set<FileItem.ID>?
        /// The "Open With" submenu, recognized in `menuNeedsUpdate(_:)` and filled on expand.
        ///
        /// Weak: the menu item holds the menu.
        weak var openWithSubmenu: NSMenu?

        /// Applies the density's row heights and reloads all cells.
        ///
        /// A density switch re-creates the table (`.id(density)` in
        /// `FilePanelView`), so in practice this acts only on the first update.
        func applyDensityIfChanged() {
            guard let tableView else { return }
            guard lastDensity != parent.density else { return }
            lastDensity = parent.density
            let rows = tableView.numberOfRows
            if rows > 0 {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows))
            }
            tableView.reloadData()
        }

        /// Resets column widths and order when the reset token has risen.
        ///
        /// The token comes from "Default View (Reset Columns)" in the toolbar's sort menu.
        func applyColumnResetIfNeeded() {
            guard parent.columnResetToken != lastColumnResetToken else { return }
            lastColumnResetToken = parent.columnResetToken
            resetColumnLayout()
        }

        /// Discards the live widths and order, restores the default layout and refits.
        ///
        /// The default is the saved user default, else the factory layout. The
        /// Name column then fills the remaining width, as on the first launch.
        func resetColumnLayout() {
            guard let tableView else { return }
            parent.layoutStore.reset()
            // Hold the guard over the entire reset, including the refit, and
            // release it with `defer`. Otherwise `tableViewColumnDidResize`
            // would save the refitted Name width back into the just-cleared
            // keys (an orphan key).
            isRestoringColumnLayout = true
            defer { isRestoringColumnLayout = false }
            let order = parent.layoutStore.defaultColumnOrder()
            for targetIndex in order.indices {
                let identifier = NSUserInterfaceItemIdentifier(order[targetIndex])
                if let currentIndex = tableView.tableColumns.firstIndex(where: { $0.identifier == identifier }),
                   currentIndex != targetIndex {
                    tableView.moveColumn(currentIndex, toColumn: targetIndex)
                }
            }
            for column in tableView.tableColumns {
                if let factory = NativeFileTableView.defaultColumnWidths[column.identifier.rawValue] {
                    // reset() cleared the live keys → width(for:) now returns
                    // the user default (if saved), otherwise the factory value.
                    column.width = parent.layoutStore.width(for: column.identifier.rawValue,
                                                                  defaultWidth: factory)
                }
            }
            if let scrollView = tableView.enclosingScrollView {
                fitColumnsToVisibleWidth(in: scrollView)
            }
        }

        /// Saves the live column layout (order and widths) as the user default when the save token has risen.
        ///
        /// Only the active panel saves. Otherwise the other panel, which may
        /// have different widths, would overwrite the saved state.
        func applyColumnSaveIfNeeded() {
            guard parent.columnSaveToken != lastColumnSaveToken else { return }
            lastColumnSaveToken = parent.columnSaveToken
            guard parent.isActive, let tableView else { return }
            tableView.layoutSubtreeIfNeeded()
            let columns = tableView.tableColumns.filter { !$0.isHidden }
            let order = columns.map { $0.identifier.rawValue }
            var widths: [String: CGFloat] = [:]
            for column in columns { widths[column.identifier.rawValue] = column.width }
            parent.layoutStore.saveAsUserDefault(order: order, widths: widths)
        }

        /// Reloads the table only when the items, the folder sizes or the compare status changed.
        ///
        /// A pure cursor or selection change skips the reload, and
        /// `updateVisibleRowViews()` refreshes the highlight instead. That keeps
        /// scrolling to the cursor reliable instead of fighting a full re-layout.
        ///
        /// - Returns: `true` if `parent.items` itself changed (ordering, filter, or directory reload).
        @discardableResult
        func reloadIfItemsChanged() -> Bool {
            guard let tableView else { return false }
            let itemsChanged = parent.items != lastReloadedItems
            if itemsChanged
                || parent.folderSizes != lastFolderSizes
                || parent.compareStateGeneration != lastCompareStateGeneration {
                lastReloadedItems = parent.items
                lastFolderSizes = parent.folderSizes
                lastCompareStateGeneration = parent.compareStateGeneration
                tableView.reloadData()
            }
            return itemsChanged
        }

        /// Size-column text: a computed folder size (or "…" while computing),
        /// otherwise the item's own size description.
        private func sizeText(for item: FileItem) -> String {
            if item.needsComputedSize, let state = parent.folderSizes[item.id] {
                switch state {
                case .computing:
                    return "…"
                case .computed(let logical, _):
                    return ByteCountFormatter.fileSize(logical)
                }
            }
            return item.sizeDescription
        }

        /// Mirrors the marks into NSTableView's native selection and restyles the visible rows.
        func syncSelectionFromModel() {
            guard let tableView else { return }
            let indexes = IndexSet(parent.items.enumerated().compactMap { index, item in
                parent.selection.contains(item.id) && !item.isParentEntry ? index : nil
            })
            if tableView.selectedRowIndexes != indexes {
                isSyncingSelection = true
                tableView.selectRowIndexes(indexes, byExtendingSelection: false)
                isSyncingSelection = false
            }
            updateVisibleRowViews()
        }

        func scrollCursorIntoViewIfNeeded(itemsChanged: Bool = false) {
            let currentCursor = parent.cursorID
            guard currentCursor != lastScrolledCursorID || itemsChanged else { return }
            lastScrolledCursorID = currentCursor
            guard currentCursor != nil else { return }
            // Deferred to after the current layout pass; the cursor row is
            // resolved again inside the block, because the items may change.
            //
            // The header covers the top `headerHeight` points of the clip view
            // (see `reportVisibleRows(in:)`). At the top, origin.y is therefore
            // -headerHeight, not 0, and the uncovered band is
            // [origin.y + headerHeight, origin.y + clipHeight]. Scrolling must
            // honor that bound; otherwise the cursor row parks behind the header.
            DispatchQueue.main.async { [weak self] in
                guard let self, let tableView = self.tableView,
                      let scrollView = tableView.enclosingScrollView,
                      let cursorID = self.parent.cursorID,
                      let row = self.parent.items.firstIndex(where: { $0.id == cursorID }),
                      row >= 0, row < tableView.numberOfRows else { return }
                let rowRect = tableView.rect(ofRow: row)
                let clipView = scrollView.contentView
                let clipHeight = clipView.bounds.height
                guard clipHeight > 0 else { return }
                let headerHeight = tableView.headerView?.frame.height ?? 0
                let originY = clipView.bounds.origin.y
                let visibleTop = originY + headerHeight
                let visibleBottom = originY + clipHeight
                // When the cursor is on the first real row, also reveal the
                // ".." row above it, so ".." does not stay behind the header.
                let topRow = (row > 0 && self.parent.items[row - 1].isParentEntry) ? row - 1 : row
                let topRowRect = tableView.rect(ofRow: topRow)
                var targetY = originY
                if topRowRect.minY < visibleTop {
                    targetY = topRowRect.minY - headerHeight
                } else if rowRect.maxY > visibleBottom {
                    targetY = rowRect.maxY - clipHeight
                } else {
                    return
                }
                let minOriginY = -headerHeight
                let maxOriginY = max(minOriginY, tableView.bounds.height - clipHeight)
                targetY = min(max(minOriginY, targetY), maxOriginY)
                clipView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
            }
        }

        /// Applies the stored column order; `makeColumn` has already set the widths.
        func restoreColumnLayout() {
            guard let tableView else { return }
            isRestoringColumnLayout = true
            defer { isRestoringColumnLayout = false }

            let order = parent.layoutStore.order()
            for targetIndex in order.indices {
                let identifier = NSUserInterfaceItemIdentifier(order[targetIndex])
                guard let currentIndex = tableView.tableColumns.firstIndex(where: { $0.identifier == identifier }), currentIndex != targetIndex else { continue }
                tableView.moveColumn(currentIndex, toColumn: targetIndex)
            }
        }

        func updateColumnTitles() {
            guard let tableView else { return }
            NativeFileTableView.applySortTitles(to: tableView, sortKey: parent.sortKey, ascending: parent.sortAscending)
        }

        /// Fits the columns to the visible width of `scrollView` (see `NativeFileTableView.fittedWidths`).
        func fitColumnsToVisibleWidth(in scrollView: NSScrollView) {
            guard let tableView else { return }
            let contentWidth = scrollView.contentSize.width
            guard contentWidth > 50 else { return }
            let visibleColumns = tableView.tableColumns.filter { !$0.isHidden }
            guard !visibleColumns.isEmpty,
                  let nameColumn = tableView.tableColumn(withIdentifier: .nameColumn) else { return }

            // The style's inset and row padding also take visible width (see
            // `horizontalColumnOverhead`). Ignoring them would push the last
            // column past the visible edge and clip its text.
            let available = contentWidth - 1 - tableView.horizontalColumnOverhead
            let fixedColumns = visibleColumns.filter { $0.identifier != .nameColumn }

            /// Desired width from the store, not the current display width.
            ///
            /// The display width may already be shrunk; reading the store keeps
            /// the fit reversible when the panel grows again.
            func preferredWidth(_ column: NSTableColumn) -> CGFloat {
                let factory = NativeFileTableView.defaultColumnWidths[column.identifier.rawValue] ?? column.width
                return parent.layoutStore.width(for: column.identifier.rawValue, defaultWidth: factory)
            }
            // These widths are DISPLAY-only and must NOT be persisted
            // (otherwise the shrunk value counts as the desired one).
            let wasRestoring = isRestoringColumnLayout
            isRestoringColumnLayout = true
            defer { isRestoringColumnLayout = wasRestoring }

            // Fit "12 bytes" and a short timestamp including minutes, unless
            // the user chose a narrower column. List uses a larger font.
            let fixed = fixedColumns.map { column in
                let preferred = preferredWidth(column)
                let readable: CGFloat
                switch column.identifier {
                case .sizeColumn: readable = 78
                case .dateColumn: readable = parent.density == .standard ? 122 : 130
                default: readable = column.minWidth
                }
                return (preferred: preferred, min: max(column.minWidth, min(preferred, readable)))
            }
            let nameBudget = available - fixed.reduce(CGFloat(0)) { $0 + $1.min }
            let fitted = NativeFileTableView.fittedWidths(
                available: available, fixed: fixed,
                nameMin: max(nameColumn.minWidth, min(140, nameBudget)), nameMax: nameColumn.maxWidth)
            for (column, width) in zip(fixedColumns, fitted.fixed) { column.width = width }
            nameColumn.width = fitted.name

            resetHorizontalClipOffset(in: scrollView)
        }

        private func resetHorizontalClipOffset(in scrollView: NSScrollView) {
            let clipView = scrollView.contentView
            let currentOrigin = clipView.bounds.origin
            clipView.scroll(to: NSPoint(x: 0, y: currentOrigin.y))
            scrollView.reflectScrolledClipView(clipView)
        }

        private func configure(rowView: CommanderRowView, for row: Int) {
            // Finder-like alternating row bands only in the list density.
            rowView.alternating = parent.density == .comfortable
            rowView.isOddRow = row % 2 == 1
            guard row >= 0, row < parent.items.count else {
                rowView.isCursor = false
                rowView.isMarked = false
                rowView.isActivePanel = parent.isActive
                return
            }
            let item = parent.items[row]
            rowView.isCursor = parent.cursorID == item.id
            rowView.isMarked = parent.selection.contains(item.id)
            rowView.isActivePanel = parent.isActive
        }

        func updateVisibleRowViews() {
            guard let tableView else { return }
            let nameColumnIndex = tableView.column(withIdentifier: .nameColumn)
            tableView.enumerateAvailableRowViews { rowView, row in
                guard let commanderRowView = rowView as? CommanderRowView else { return }
                self.configure(rowView: commanderRowView, for: row)
                commanderRowView.needsDisplay = true
                // The marked-name styling (semibold + amber) lives in the
                // CELL, not the row view -- restyle it in the same pass,
                // otherwise it lags behind selection changes until the next
                // scroll or reload.
                guard nameColumnIndex >= 0, row >= 0, row < self.parent.items.count,
                      let nameCell = commanderRowView.view(atColumn: nameColumnIndex) as? NameCellView else { return }
                let item = self.parent.items[row]
                nameCell.applyMarkedStyle(self.parent.selection.contains(item.id),
                                          isHidden: item.isHidden,
                                          nameFontSize: self.parent.density.nameFontSize)
            }
        }
    }
}

/// The table view that owns a column layout.
///
/// Standard and List each keep their own widths, order and saved user
/// default. Tiles (`grid`) have no columns and no scope.
enum ColumnLayoutScope: String {
    case standard
    case list
}

/// Stores column widths and order in `UserDefaults`, separately per scope (Standard, List).
///
/// It is module-internal, so `AppViewModel.resetColumnLayout()` can clear the
/// matching store directly. "Default View (Reset Columns)" then works even
/// when no table exists.
final class ColumnLayoutStore {
    /// Fixed instance per view (no mutable cache → no concurrency traps).
    static let standard = ColumnLayoutStore(scope: .standard)
    static let list = ColumnLayoutStore(scope: .list)

    static func store(for scope: ColumnLayoutScope) -> ColumnLayoutStore {
        switch scope {
        case .standard: return standard
        case .list:     return list
        }
    }

    private let scope: ColumnLayoutScope
    private let defaults: UserDefaults
    // Keys are namespaced by view: "…ColumnWidth.standard.name" etc.
    private var orderKey: String { "SudoCommander.ColumnOrder.\(scope.rawValue)" }
    private var widthPrefix: String { "SudoCommander.ColumnWidth.\(scope.rawValue)." }
    /// Key of the user-default order saved by "Save Current View".
    ///
    /// It ranks between the factory default and the live layout: "Default View
    /// (Reset Columns)" restores it instead of the factory values.
    private var userDefaultOrderKey: String { "SudoCommander.UserDefaultColumnOrder.\(scope.rawValue)" }
    private var userDefaultWidthPrefix: String { "SudoCommander.UserDefaultColumnWidth.\(scope.rawValue)." }
    private let defaultOrder = [
        NSUserInterfaceItemIdentifier.nameColumn.rawValue,
        NSUserInterfaceItemIdentifier.sizeColumn.rawValue,
        NSUserInterfaceItemIdentifier.dateColumn.rawValue,
        NSUserInterfaceItemIdentifier.typeColumn.rawValue
    ]

    /// Creates the store for `scope`; tests inject their own `defaults` suite.
    ///
    /// `.standard` does not suit tests: the live tables write column layouts
    /// there while a test runs.
    init(scope: ColumnLayoutScope, defaults: UserDefaults = .standard) {
        self.scope = scope
        self.defaults = defaults
    }

    /// Copies the former global column keys into both scopes, once.
    ///
    /// Standard and List then start with the previous layout. The copy is
    /// non-destructive (the old keys remain) and idempotent through the
    /// `ColumnLayoutMigratedV2` flag. It must run at startup, before the first
    /// table is built.
    static func migrateLegacyLayoutIfNeeded(defaults: UserDefaults = .standard) {
        let flagKey = "SudoCommander.ColumnLayoutMigratedV2"
        guard !defaults.bool(forKey: flagKey) else { return }

        let ids = [
            NSUserInterfaceItemIdentifier.nameColumn.rawValue,
            NSUserInterfaceItemIdentifier.sizeColumn.rawValue,
            NSUserInterfaceItemIdentifier.dateColumn.rawValue,
            NSUserInterfaceItemIdentifier.typeColumn.rawValue
        ]
        for scope in [ColumnLayoutScope.standard, .list] {
            let s = scope.rawValue
            // Order (live + user default).
            copyIfPresent("SudoCommander.ColumnOrder", to: "SudoCommander.ColumnOrder.\(s)", defaults)
            copyIfPresent("SudoCommander.UserDefaultColumnOrder", to: "SudoCommander.UserDefaultColumnOrder.\(s)", defaults)
            // Widths per column (live + user default).
            for id in ids {
                copyIfPresent("SudoCommander.ColumnWidth.\(id)", to: "SudoCommander.ColumnWidth.\(s).\(id)", defaults)
                copyIfPresent("SudoCommander.UserDefaultColumnWidth.\(id)", to: "SudoCommander.UserDefaultColumnWidth.\(s).\(id)", defaults)
            }
        }

        // Set the flag only after the copy. If the app stops midway, the
        // idempotent migration runs again on the next launch instead of
        // staying half done.
        defaults.set(true, forKey: flagKey)
    }

    /// Removes the stored Name widths once (flag `ColumnNameAutofillCleanupV1`).
    ///
    /// They were auto-fill artifacts, not user choices. The Name column always
    /// fills the remaining width (see `NativeFileTableView.fittedWidths`).
    static func cleanupAutofilledNameWidthsIfNeeded(defaults: UserDefaults = .standard) {
        let flagKey = "SudoCommander.ColumnNameAutofillCleanupV1"
        guard !defaults.bool(forKey: flagKey) else { return }
        for key in ["SudoCommander.ColumnWidth.name",
                    "SudoCommander.ColumnWidth.standard.name",
                    "SudoCommander.ColumnWidth.list.name"] {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: flagKey)
    }

    /// Copies a UserDefaults value only if the source exists AND the
    /// target is still empty (idempotent, overwrites nothing).
    private static func copyIfPresent(_ sourceKey: String, to targetKey: String, _ defaults: UserDefaults) {
        guard defaults.object(forKey: sourceKey) != nil,
              defaults.object(forKey: targetKey) == nil else { return }
        defaults.set(defaults.object(forKey: sourceKey), forKey: targetKey)
    }

    /// Effective width of a column: live value (in-progress adjustment) →
    /// user default → factory default.
    func width(for identifier: String, defaultWidth: CGFloat) -> CGFloat {
        let live = defaults.double(forKey: widthPrefix + identifier)
        if live > 0 { return CGFloat(live) }
        let userDefault = defaults.double(forKey: userDefaultWidthPrefix + identifier)
        if userDefault > 0 { return CGFloat(userDefault) }
        return defaultWidth
    }

    func saveWidth(_ width: CGFloat, for identifier: String) {
        defaults.set(Double(width), forKey: widthPrefix + identifier)
    }

    /// The live order, else the user default order; unknown IDs are dropped and missing columns appended.
    func order() -> [String] {
        let saved = defaults.stringArray(forKey: orderKey)
            ?? defaults.stringArray(forKey: userDefaultOrderKey)
            ?? []
        let validSaved = saved.filter { defaultOrder.contains($0) }
        let missing = defaultOrder.filter { !validSaved.contains($0) }
        return validSaved + missing
    }

    func saveOrder(_ order: [String]) {
        defaults.set(order.filter { defaultOrder.contains($0) }, forKey: orderKey)
    }

    /// Column order for "Default View (Reset Columns)": the user default if saved, else the factory order.
    func defaultColumnOrder() -> [String] {
        if let userOrder = defaults.stringArray(forKey: userDefaultOrderKey) {
            let valid = userOrder.filter { defaultOrder.contains($0) }
            let missing = defaultOrder.filter { !valid.contains($0) }
            return valid + missing
        }
        return defaultOrder
    }

    /// Saves the given layout (order and column widths) as the user default.
    ///
    /// "Default View (Reset Columns)" then restores it, and new tables start from it.
    func saveAsUserDefault(order: [String], widths: [String: CGFloat]) {
        let validOrder = order.filter { defaultOrder.contains($0) }
        defaults.set(validOrder, forKey: userDefaultOrderKey)
        for (identifier, width) in widths where defaultOrder.contains(identifier) && width > 0 {
            defaults.set(Double(width), forKey: userDefaultWidthPrefix + identifier)
        }
    }

    /// Whether the user saved a column layout for this scope.
    func hasUserDefault() -> Bool {
        defaults.stringArray(forKey: userDefaultOrderKey) != nil
    }

    /// Discards the live widths and order for "Default View (Reset Columns)".
    ///
    /// `width(for:defaultWidth:)` and `order()` then fall back to the user
    /// default, else the factory values. The next table starts clean.
    func reset() {
        defaults.removeObject(forKey: orderKey)
        for identifier in defaultOrder {
            defaults.removeObject(forKey: widthPrefix + identifier)
        }
    }
}

extension NativeFileTableView {
    /// Column widths that make the table flush with the visible width.
    ///
    /// The fixed columns (Size, Date Modified, Kind) keep their preferred widths. The Name
    /// column fills the rest, so the last column ends at the right edge; a stored Name width
    /// plays no role. A gap remains only when Name reaches its maximum width. When the panel
    /// is too narrow, Name drops to its minimum and the fixed columns shrink proportionally,
    /// never below their own minimum.
    ///
    /// - Parameters:
    ///   - available: The visible width minus the table's horizontal overhead
    ///     (style inset, row padding and intercell spacing, see
    ///     `NSTableView.horizontalColumnOverhead`).
    ///   - fixed: Preferred and minimum width of each fixed column, in display order.
    ///   - nameMin: Minimum width of the Name column.
    ///   - nameMax: Maximum width of the Name column.
    /// - Returns: The width of each fixed column (same order) and of the Name column.
    static func fittedWidths(
        available: CGFloat, fixed: [(preferred: CGFloat, min: CGFloat)],
        nameMin: CGFloat, nameMax: CGFloat
    ) -> (fixed: [CGFloat], name: CGFloat) {
        let preferred = fixed.map { max($0.min, $0.preferred) }
        let preferredSum = preferred.reduce(0, +)
        if available - preferredSum >= nameMin {
            return (preferred, min(nameMax, floor(available - preferredSum)))
        }
        // Only distribute space above the minima. Scaling the entire widths
        // and clamping each afterwards can exceed the available space.
        let minimumSum = fixed.reduce(CGFloat(0)) { $0 + $1.min }
        let extra = max(0, available - nameMin - minimumSum)
        guard preferredSum > minimumSum else { return (preferred, nameMin) }
        var allocated: CGFloat = 0
        var weight: CGFloat = 0
        let widths = zip(fixed, preferred).map { column, width in
            weight += width - column.min
            let cumulative = floor(weight * extra / (preferredSum - minimumSum))
            defer { allocated = cumulative }
            return column.min + cumulative - allocated
        }
        return (widths, nameMin)
    }
}

extension NativeFileTableView.Coordinator {
    /// Refits the columns when the visible width changes without a frame change of the scroll view.
    ///
    /// That happens when the vertical scroller appears after a listing loaded;
    /// the taller List rows make it common. Without the refit, the last column
    /// ends up under the scroller.
    func observeVisibleWidth(of scrollView: NSScrollView) {
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification, object: scrollView.contentView)
    }

    /// Removes the observer added by `observeVisibleWidth(of:)`.
    func stopObservingVisibleWidth(of scrollView: NSScrollView) {
        NotificationCenter.default.removeObserver(
            self, name: NSView.frameDidChangeNotification, object: scrollView.contentView)
    }

    @objc private func clipViewFrameDidChange(_ notification: Notification) {
        guard let scrollView = (notification.object as? NSClipView)?.enclosingScrollView else { return }
        fitColumnsToVisibleWidth(in: scrollView)
    }
}

private extension NSUserInterfaceItemIdentifier {
    static let nameColumn = NSUserInterfaceItemIdentifier("name")
    static let sizeColumn = NSUserInterfaceItemIdentifier("size")
    static let dateColumn = NSUserInterfaceItemIdentifier("date")
    static let typeColumn = NSUserInterfaceItemIdentifier("type")
    static let rowView = NSUserInterfaceItemIdentifier("rowView")
    static let nameCell = NSUserInterfaceItemIdentifier("nameCell")
    static let sizeCell = NSUserInterfaceItemIdentifier("sizeCell")
    static let dateCell = NSUserInterfaceItemIdentifier("dateCell")
    static let typeCell = NSUserInterfaceItemIdentifier("typeCell")
}
