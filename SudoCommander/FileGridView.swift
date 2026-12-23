import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Pure click and drag logic of the tile grid, unit-tested without UI.
///
/// The click rules match the table's `NativeFileTableView.Coordinator.handleRowMouseDown`,
/// and the dragged set matches its `beginRowDrag`.
enum GridInteraction {
    /// Result of a click: the new cursor and/or the new selection.
    ///
    /// `nil` leaves the value unchanged.
    struct ClickResult: Equatable {
        var cursorID: FileItem.ID?
        var selection: Set<FileItem.ID>?
    }

    /// Click logic with modifiers, identical to the table's.
    ///
    /// - ⇧: adds the range from the cursor (anchor) to the clicked item to the
    ///   selection and moves the cursor onto the clicked item.
    /// - ⌘: toggles the clicked item's selection; the cursor stays. On "..",
    ///   only the cursor moves there.
    /// - Otherwise: moves the cursor onto the item and clears the selection.
    static func clickResult(item: FileItem,
                            items: [FileItem],
                            selection: Set<FileItem.ID>,
                            cursorID: FileItem.ID?,
                            modifiers: NSEvent.ModifierFlags) -> ClickResult {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask)

        if mods.contains(.shift) {
            let anchorIndex = cursorID.flatMap { id in items.firstIndex { $0.id == id } }
                ?? (items.firstIndex { $0.id == item.id } ?? 0)
            let clickIndex = items.firstIndex { $0.id == item.id } ?? anchorIndex
            var ids = selection
            for index in min(anchorIndex, clickIndex)...max(anchorIndex, clickIndex) where index >= 0 && index < items.count {
                let rangeItem = items[index]
                if !rangeItem.isParentEntry { ids.insert(rangeItem.id) }
            }
            return ClickResult(cursorID: item.id, selection: ids)
        }

        if mods.contains(.command) {
            if item.isParentEntry { return ClickResult(cursorID: item.id, selection: nil) }
            var ids = selection
            if ids.contains(item.id) { ids.remove(item.id) } else { ids.insert(item.id) }
            return ClickResult(cursorID: nil, selection: ids)
        }

        return ClickResult(cursorID: item.id, selection: selection.isEmpty ? nil : [])
    }

    /// URLs for a drag-out, like the table's `beginRowDrag`.
    ///
    /// A selected item drags the whole selection, otherwise just itself. "..",
    /// virtual archive entries and remote entries are never dragged.
    static func draggableURLs(for item: FileItem,
                              items: [FileItem],
                              selection: Set<FileItem.ID>) -> [URL] {
        if selection.contains(item.id) {
            return items
                .filter { selection.contains($0.id) && !$0.isParentEntry && !$0.isArchiveEntry && !$0.isRemote }
                .map(\.url)
        }
        if item.isParentEntry || item.isArchiveEntry || item.isRemote { return [] }
        return [item.url]
    }
}

/// Tile view (Finder-style icons), the alternative to the table.
///
/// It renders the same `FileItem`s. Cursor, selection and double-click follow
/// the table's rules, and the context menu has the table's commands except
/// "Open With". Tiles only copy by drag, and a drop goes into the current
/// folder. Keyboard navigation stays with `KeyEventCatcher`. The grid reports
/// its column count (`onColumnCountChange`), so ↑/↓ move by a whole row.
struct FileGridView: View {
    let items: [FileItem]
    let sections: [GridSection]
    let cursorID: FileItem.ID?
    let selection: Set<FileItem.ID>
    let compareStatus: [FileItem.ID: CompareStatus]
    let isActive: Bool
    /// The panel this grid belongs to — recorded as the source of a tile drag.
    let side: PanelSide
    /// Whether the panel shows the inside of an archive. There it only navigates
    /// and copies out (F5), so the context menus disable every other command.
    var isInArchive = false
    /// Whether the panel shows a remote SSH/SFTP folder.
    var isRemote = false

    let onActivate: () -> Void
    /// Returns keyboard focus to `KeyEventCatcher` after a click in the grid.
    ///
    /// The click may move first responder to the scroll view; arrow keys would
    /// then scroll instead of moving the cursor.
    let onReclaimKeyFocus: () -> Void
    let onCursor: (FileItem.ID) -> Void
    let onSelection: (Set<FileItem.ID>) -> Void
    /// Validates this menu’s original tab and folder against the live panel; restores only surviving marks.
    let onPrepareContext: (FileItem.ID?, Set<FileItem.ID>) -> Bool
    let onDoubleClick: () -> Void
    let onColumnCountChange: (Int) -> Void
    /// (files, panel whose tiles the drag started in — nil for Finder and other sources).
    let onDropFiles: ([URL], PanelSide?) -> Void

    // Context menu: the table's commands except "Open With".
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
    let onContextTerminalHere: () -> Void
    /// "Open in …": installed dev tools (dynamic, see DevToolCatalog).
    let devTools: [DevToolMenuEntry]
    let onContextOpenInTool: (String) -> Void

    // Background context menu (right-click between the tiles).
    let useGroups: Bool
    let sortKey: PanelSortKey
    let onToggleGroups: () -> Void
    let onSort: (PanelSortKey) -> Void
    /// "New ▸": new folder + file templates.
    let onContextNewFolder: () -> Void
    let onContextNewFile: (FileTemplate) -> Void

    private let tileWidth: CGFloat = 100
    private let tileHeight: CGFloat = 92
    private let spacing: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let columns = columnCount(forWidth: geo.size.width)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    gridContent(columns: columns)
                        // Content fills at least the viewport height, so the
                        // area BELOW the tiles also belongs to the click-/right-clickable
                        // background surface.
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                        .background(
                            // Native mouse handling of the EMPTY area: left-click
                            // activates + clears the selection, right-click opens
                            // the background context menu (group / sort). The
                            // tiles sit as an overlay IN FRONT and catch their
                            // own clicks/menus themselves.
                            GridBackgroundInteraction(
                                onLeftClick: {
                                    onActivate()
                                    if !selection.isEmpty { onSelection([]) }
                                    onReclaimKeyFocus()
                                },
                                makeMenu: { makeBackgroundNSMenu() }
                            )
                        )
                }
                .onChange(of: cursorID) { _, newID in
                    guard let id = newID else { return }
                    withAnimation(.easeInOut(duration: 0.12)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .onChange(of: geo.size.width > 0 ? columns : nil, initial: true) { _, measured in
                if let measured { onColumnCountChange(measured) }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                handleDrop(providers)
            }
        }
    }

    // MARK: - Grid content (flat or grouped)

    @ViewBuilder
    private func gridContent(columns: Int) -> some View {
        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns)
        if useGroups {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    sectionHeader(section.label)
                    LazyVGrid(columns: gridColumns, spacing: spacing) {
                        ForEach(section.items) { item in
                            tile(item).id(item.id)
                        }
                    }
                    .padding(.horizontal, spacing)
                    .padding(.bottom, spacing)
                }
            }
            .padding(.top, 4)
        } else {
            LazyVGrid(columns: gridColumns, spacing: spacing) {
                ForEach(items) { item in
                    tile(item).id(item.id)
                }
            }
            .padding(spacing)
        }
    }

    private func sectionHeader(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, spacing + 4)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    // MARK: - Background context menu (native)

    /// "New ▸" submenu (folder + file templates) — identical in both grid menus
    /// (item + background).
    private func appendNewSubmenu(to menu: NSMenu) {
        let newItem = NSMenuItem(title: String(localized: "New"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let outsideArchive = !isInArchive
        let isLocal = outsideArchive && !isRemote
        sub.addItem(ClosureMenuItem(title: String(localized: "Folder"), enabled: outsideArchive) { inMenuFolder(onContextNewFolder) })
        sub.addItem(.separator())
        for template in FileTemplate.allCases {
            sub.addItem(ClosureMenuItem(title: template.menuTitle, enabled: isLocal) {
                inMenuFolder { onContextNewFile(template) }
            })
        }
        newItem.submenu = sub
        newItem.isEnabled = outsideArchive
        menu.addItem(newItem)
    }

    private func makeBackgroundNSMenu() -> NSMenu {
        let menu = NSMenu()
        // Off, so that "New" stays disabled inside an archive.
        menu.autoenablesItems = false

        appendNewSubmenu(to: menu)
        menu.addItem(.separator())

        let groupsItem = ClosureMenuItem(title: String(localized: "Use Groups"), enabled: true) { inMenuFolder(onToggleGroups) }
        groupsItem.state = useGroups ? .on : .off
        menu.addItem(groupsItem)

        menu.addItem(.separator())

        let sortItem = NSMenuItem(title: String(localized: "Sort By"), action: nil, keyEquivalent: "")
        let sortSub = NSMenu()
        func addSort(_ key: PanelSortKey, _ title: String) {
            let item = ClosureMenuItem(title: title, enabled: true) { inMenuFolder { onSort(key) } }
            item.state = sortKey == key ? .on : .off
            sortSub.addItem(item)
        }
        addSort(.name, String(localized: "Name"))
        addSort(.fileType, String(localized: "Kind"))
        addSort(.modificationDate, String(localized: "Date Modified"))
        addSort(.size, String(localized: "Size"))
        sortItem.submenu = sortSub
        menu.addItem(sortItem)

        return menu
    }

    // MARK: - Tile

    @ViewBuilder
    private func tile(_ item: FileItem) -> some View {
        let isCursor = item.id == cursorID
        let isMarked = selection.contains(item.id)
        VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Image(nsImage: item.systemIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)
                if let status = compareStatus[item.id], status.needsMarker {
                    Circle()
                        .fill(Self.compareColor(status))
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 3, y: -2)
                        .help(status.markerDescription)
                }
            }
            .frame(height: 48)

            Text(item.displayName)
                .font(.system(size: 11))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .foregroundStyle(item.isHidden ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity)
        }
        .frame(width: tileWidth, height: tileHeight)
        .padding(4)
        .background(tileBackground(isCursor: isCursor, isMarked: isMarked))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isCursor ? Color.accentColor.opacity(isActive ? 0.9 : 0.4) : Color.clear,
                        lineWidth: 1.5)
        )
        // Mouse handling via an AppKit overlay view instead of SwiftUI gestures:
        // - reliable, location-aware `clickCount` (double-clicking tile A
        //   then B doesn't trigger a spurious double-click — unlike the
        //   time-based SwiftUI `NSApp.currentEvent`)
        // - real multi-selection drag (SwiftUI's `.onDrag` can only carry ONE item)
        // - native context menu (NSMenu)
        .overlay(
            GridTileInteraction(
                help: item.displayName,
                onClick: { modifiers, clickCount in
                    onActivate()
                    if clickCount >= 2 {
                        onCursor(item.id)
                        onDoubleClick()
                    } else {
                        handleClick(item: item, modifiers: modifiers)
                    }
                    onReclaimKeyFocus()
                },
                draggableURLs: { draggableURLs(for: item) },
                dragIcon: item.systemIcon,
                dragSide: side,
                makeMenu: { makeContextNSMenu(for: item) }
            )
        )
    }

    /// URLs for a drag-out (multi-selection considered) — delegates
    /// to the testable `GridInteraction.draggableURLs`.
    private func draggableURLs(for item: FileItem) -> [URL] {
        GridInteraction.draggableURLs(for: item, items: items, selection: selection)
    }

    private func tileBackground(isCursor: Bool, isMarked: Bool) -> some View {
        // Hue separates the roles (same scheme as the table rows): marked
        // tiles fill amber -- fixed systemOrange, independent of the user's
        // accent color -- while the cursor keeps the accent. Cursor ON a
        // marked tile = amber fill + the existing accent STROKE (drawn by
        // the caller), so both states stay readable at once.
        if isMarked {
            return RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .systemOrange).opacity(isActive ? 0.22 : 0.10))
        }
        return RoundedRectangle(cornerRadius: 8)
            .fill(Color.accentColor.opacity(isCursor ? (isActive ? 0.30 : 0.12) : 0))
    }

    // MARK: - Context menu (native NSMenu, built by the tile overlay on right-click)

    func makeContextNSMenu(for item: FileItem) -> NSMenu {
        guard !item.isParentEntry else { return makeBackgroundNSMenu() }
        let marks: Set<FileItem.ID> = selection.contains(item.id)
            ? Set(items.lazy.filter { !$0.isParentEntry && selection.contains($0.id) }.map(\.id)) : []
        let single = marks.count <= 1
        let menu = NSMenu()
        menu.autoenablesItems = false
        // Inside an archive only "Open" and "Reveal in Finder" work; on a remote
        // server, local-only actions are disabled and delete is permanent ("Delete").
        let outsideArchive = !isInArchive
        let isLocal = outsideArchive && !isRemote
        func add(_ title: String, enabled: Bool = true, _ handler: @escaping () -> Void) {
            menu.addItem(ClosureMenuItem(title: title, enabled: enabled, handler: handler))
        }

        func addItem(_ title: String, enabled: Bool = true, _ handler: @escaping () -> Void) {
            add(title, enabled: enabled) {
                guard onPrepareContext(item.id, marks) else { return }
                onActivate()
                handler()
            }
        }

        appendNewSubmenu(to: menu)
        menu.addItem(.separator())
        addItem(String(localized: "Open"), enabled: single, onDoubleClick)
        menu.addItem(.separator())
        addItem(String(localized: "Rename"), enabled: outsideArchive && single, onContextRename)
        addItem(String(localized: "Copy Name"), enabled: outsideArchive, onContextCopyName)
        addItem(String(localized: "Copy Name + Path"), enabled: outsideArchive, onContextCopyNameAndPath)
        if single && item.isRecursiveSearchResult {
            addItem(String(localized: "Show in Enclosing Folder"), onContextRevealInFolder)
        }
        addItem(String(localized: "Duplicate"), enabled: isLocal, onContextDuplicate)
        addItem(String(localized: "Reveal in Finder"), enabled: !isRemote, onContextRevealInFinder)
        addItem(String(localized: "Get Info"), enabled: isLocal, onContextGetInfo)
        menu.addItem(.separator())
        addItem(String(localized: "Compress (ZIP) …"), enabled: isLocal, onContextPackArchive)
        let isExtractable = !item.isDirectoryLike && !item.isRemote && !item.isArchiveEntry
            && single && ArchiveService.isSupported(item.url)
        if isExtractable {
            addItem(String(localized: "Extract"), onContextExtractArchive)
        }
        menu.addItem(.separator())
        add(String(localized: "Open Terminal Here"), enabled: isLocal) { inMenuFolder(onContextTerminalHere) }
        if !devTools.isEmpty {
            // "Open in …" — dynamic submenu (installed tools only).
            let openInItem = NSMenuItem(title: String(localized: "Open in …"), action: nil, keyEquivalent: "")
            let toolsMenu = NSMenu()
            for tool in devTools {
                toolsMenu.addItem(ClosureMenuItem(title: tool.title, enabled: true) {
                    inMenuFolder { onContextOpenInTool(tool.id) }
                })
            }
            openInItem.submenu = toolsMenu
            openInItem.isEnabled = isLocal
            menu.addItem(openInItem)
        }
        menu.addItem(.separator())
        addItem(String(localized: "Cut"), enabled: isLocal, onContextCut)
        addItem(String(localized: "Copy"), enabled: isLocal, onContextCopy)
        add(String(localized: "Paste"), enabled: isLocal) { inMenuFolder(onContextPaste) }
        let useDelete = isRemote || item.volumeMayLackTrash
            || items.contains { $0.volumeMayLackTrash && marks.contains($0.id) }
        let deleteTitle = useDelete ? String(localized: "Delete") : String(localized: "Move to Trash")
        addItem(deleteTitle, enabled: outsideArchive, onContextDelete)
        menu.addItem(.separator())
        return menu
    }

    private func inMenuFolder(_ action: () -> Void) {
        guard onPrepareContext(nil, []) else { return }
        onActivate()
        action()
    }

    // MARK: - Click logic (delegated to the testable GridInteraction)

    private func handleClick(item: FileItem, modifiers: NSEvent.ModifierFlags) {
        let result = GridInteraction.clickResult(
            item: item, items: items, selection: selection,
            cursorID: cursorID, modifiers: modifiers
        )
        if let cursor = result.cursorID { onCursor(cursor) }
        if let newSelection = result.selection { onSelection(newSelection) }
    }

    // MARK: - Helpers

    private func columnCount(forWidth width: CGFloat) -> Int {
        // Matches the packing behavior of `.adaptive(minimum: tileWidth)`:
        // as many columns of the minimum width as fit into the width together
        // with spacing. Account for inner padding (left+right `spacing` each).
        let usable = width - spacing * 2
        guard usable > tileWidth else { return 1 }
        return max(1, Int((usable + spacing) / (tileWidth + spacing)))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        // Read now: the URLs load asynchronously, and the end of the drag
        // clears the source. `copyDroppedFiles` activates the panel itself —
        // a drop it ignores (from this panel's own tiles) leaves it untouched.
        let sourceSide = GridDragSource.tile?.dragSide
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            onDropFiles(urls, sourceSide)
        }
        return true
    }

    private static func compareColor(_ status: CompareStatus) -> Color {
        switch status {
        case .onlyHere:         return .green
        case .differentContent: return .yellow
        case .unverified:       return .orange
        case .identical:        return .clear
        }
    }
}

/// Three-segment view-mode switcher in the toolbar: Standard (compact table), List (Finder-like) and Tiles.
struct ViewModeSwitcher: View {
    @Binding var mode: FileViewMode

    var body: some View {
        HStack(spacing: 2) {
            ForEach(FileViewMode.allCases) { candidate in
                Button {
                    mode = candidate
                } label: {
                    Image(systemName: candidate.symbolName)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 30, height: 22)
                        .contentShape(Rectangle())
                        .foregroundStyle(mode == candidate ? Color.accentColor : Color.secondary)
                        .background(
                            mode == candidate ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                }
                .buttonStyle(.plain)
                .help(candidate.help)
                .accessibilityLabel(candidate.help)
            }
        }
        .padding(2)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Toolbar sort menu for the active panel; sorting is per panel and tab.
///
/// It offers name, date modified, kind and size. Choosing the active key again
/// reverses the order, like a click on a column header; tile mode has no
/// headers. The "Columns (this view)" section saves or resets the column
/// layout of the current table view.
struct SortMenu: View {
    @ObservedObject var panel: PanelViewModel
    /// "Default View (Reset Columns)": resets the column widths and order.
    let onResetColumns: () -> Void
    /// "Save Current View": saves the column layout as the user default.
    let onSaveAsDefault: () -> Void
    /// Enables the column actions; only table views (Standard, List) have columns.
    var columnActionsEnabled: Bool = true

    static let options: [(key: PanelSortKey, title: String)] = [
        (.name, String(localized: "Name")),
        (.modificationDate, String(localized: "Date Modified")),
        (.fileType, String(localized: "Kind")),
        (.size, String(localized: "Size"))
    ]

    var body: some View {
        Menu {
            Section("Sort By") {
                ForEach(Self.options, id: \.key) { option in
                    Button {
                        panel.setSort(option.key)
                    } label: {
                        if panel.sortKey == option.key {
                            // Active key: checkmark + direction arrow.
                            Label("\(option.title)  \(panel.sortAscending ? "▲" : "▼")",
                                  systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            }
            Divider()
            Section("Columns (this view)") {
                // Saves the active panel's column widths and order as the user
                // default of this view (Standard or List).
                Button {
                    onSaveAsDefault()
                } label: {
                    Label("Save Current View", systemImage: "square.and.arrow.down")
                }
                .disabled(!columnActionsEnabled)
                // Restores the column widths and order of the saved user default,
                // else the factory layout.
                Button {
                    onResetColumns()
                } label: {
                    Label("Default View (Reset Columns)", systemImage: "arrow.counterclockwise")
                }
                .disabled(!columnActionsEnabled)
            }
        } label: {
            Label("Sort By", systemImage: "arrow.up.arrow.down")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.visible)
        .help("Sort (Name / Date Modified / Kind), save or reset the current column view — active panel")
    }
}

// MARK: - AppKit mouse handling (tiles and background)

/// NSMenuItem that fires a Swift closure (for the grid's native menus).
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, enabled: Bool, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

    @objc private func fire() { handler() }
}

/// Native mouse handling of the empty grid area behind and between the tiles.
///
/// It sits as `.background` behind the grid. The tile overlays catch their own
/// clicks and menus, so this view gets only the empty areas. A left click calls
/// `onLeftClick`; a right or Control click shows `makeMenu()`.
private struct GridBackgroundInteraction: NSViewRepresentable {
    let onLeftClick: () -> Void
    let makeMenu: () -> NSMenu

    func makeNSView(context: Context) -> GridBackgroundNSView {
        let view = GridBackgroundNSView()
        view.onLeftClick = onLeftClick
        view.makeMenu = makeMenu
        return view
    }

    func updateNSView(_ view: GridBackgroundNSView, context: Context) {
        view.onLeftClick = onLeftClick
        view.makeMenu = makeMenu
    }
}

/// AppKit view behind the grid; see `GridBackgroundInteraction`.
final class GridBackgroundNSView: NSView {
    var onLeftClick: (() -> Void)?
    var makeMenu: (() -> NSMenu)?

    override func mouseDown(with event: NSEvent) {
        // Control-click opens the context menu on macOS; forward to AppKit.
        guard !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        onLeftClick?()
    }
    override func rightMouseDown(with event: NSEvent) { super.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
}

/// The tile whose drag is in progress, nil otherwise.
///
/// The SwiftUI drop closure of the grid does not see the dragging source, which an
/// AppKit drop target reads from `draggingSource` (the table refuses a drop from
/// itself that way). A tile records itself when its drag begins and clears the
/// record when the drag ends; AppKit performs the drop before it ends the session.
/// Weak: a tile that goes away mid-drag leaves no stale source behind.
@MainActor
private enum GridDragSource {
    static weak var tile: GridTileNSView?
}

/// Transparent AppKit overlay over a tile that handles all its mouse input.
///
/// SwiftUI cannot provide this cleanly in the grid:
///  - left click (with modifiers and location-aware `clickCount`) → `onClick`
///  - drag beyond 4 pt → native dragging session with all dragged URLs
///    (multi-selection); tiles offer only a copy
///  - right or Control click → `makeMenu()` (NSMenu)
///
/// The 4-pt drag threshold matches `CommanderTableView`.
private struct GridTileInteraction: NSViewRepresentable {
    let help: String
    let onClick: (NSEvent.ModifierFlags, Int) -> Void
    let draggableURLs: () -> [URL]
    let dragIcon: NSImage
    let dragSide: PanelSide
    let makeMenu: () -> NSMenu

    func makeNSView(context: Context) -> GridTileNSView {
        let view = GridTileNSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ view: GridTileNSView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: GridTileNSView) {
        view.toolTip = help
        view.onClick = onClick
        view.draggableURLs = draggableURLs
        view.dragIcon = dragIcon
        view.dragSide = dragSide
        view.makeMenu = makeMenu
    }
}

/// AppKit view behind `GridTileInteraction`: tells a click from a drag and is the drag source.
private final class GridTileNSView: NSView, NSDraggingSource {
    var onClick: ((NSEvent.ModifierFlags, Int) -> Void)?
    var draggableURLs: (() -> [URL])?
    var dragIcon: NSImage?
    var dragSide: PanelSide?
    var makeMenu: (() -> NSMenu)?

    /// Click state held between mouseDown and mouseUp.
    ///
    /// `nil` once the gesture became a drag; mouseUp then skips `onClick`.
    private var pendingClick: (start: NSPoint, modifiers: NSEvent.ModifierFlags, clickCount: Int, canDrag: Bool)?

    // Clean down/dragged/up pattern instead of a nested
    // `nextEvent` tracking loop: more robust (no foreign events in our own
    // loop), and a simple click isn't accidentally treated as a drag.
    override func mouseDown(with event: NSEvent) {
        // Control-click opens the context menu on macOS; forward to AppKit.
        guard !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Drag only on a plain click: ⌘ toggles and ⇧ extends the selection.
        // Unlike the table, there is no ⌘ move drag.
        let canDrag = event.clickCount == 1 && modifiers.isDisjoint(with: [.command, .shift])
        pendingClick = (event.locationInWindow, modifiers, event.clickCount, canDrag)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let info = pendingClick, info.canDrag else { return }
        let p = event.locationInWindow
        let threshold: CGFloat = 4
        if abs(p.x - info.start.x) > threshold || abs(p.y - info.start.y) > threshold {
            pendingClick = nil            // consumed as a drag → no onClick in mouseUp
            beginDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let info = pendingClick else { return }   // nil ⇒ was a drag
        pendingClick = nil
        onClick?(info.modifiers, info.clickCount)
    }

    private func beginDrag(with event: NSEvent) {
        guard let urls = draggableURLs?(), !urls.isEmpty else { return }
        let icon = dragIcon ?? NSImage()
        let frame = NSRect(x: bounds.midX - 16, y: bounds.midY - 16, width: 32, height: 32)
        let draggingItems: [NSDraggingItem] = urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(frame, contents: icon)
            return item
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        GridDragSource.tile = self
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if GridDragSource.tile === self { GridDragSource.tile = nil }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeMenu?()
    }
}
