// Context menu of the file table: the item menu for a right-clicked row and
// the folder menu for a right-click below the rows or on ".." (split out of
// NativeFileTableView.swift, file split).
import AppKit

extension NativeFileTableView.Coordinator {
    /// Adds the "New ▸" submenu: a folder and the file templates.
    ///
    /// Folders can be created locally and on SSH/SFTP servers; file templates
    /// are local only. Inside an archive the entire submenu is disabled.
    private func appendNewSubmenu(to menu: NSMenu) {
        let newItem = NSMenuItem(title: String(localized: "New"), action: nil, keyEquivalent: "")
        newItem.image = Self.menuSymbol("plus")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let outsideArchive = !parent.isInArchive
        let isLocal = outsideArchive && !parent.isRemote

        let folderItem = NSMenuItem(title: String(localized: "Folder"), action: #selector(contextNewFolder(_:)), keyEquivalent: "")
        folderItem.target = self
        folderItem.image = Self.menuSymbol("folder.badge.plus")
        folderItem.isEnabled = outsideArchive
        sub.addItem(folderItem)
        sub.addItem(.separator())

        for template in FileTemplate.allCases {
            let item = NSMenuItem(title: template.menuTitle, action: #selector(contextNewFile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = template
            item.image = Self.menuSymbol(template.symbolName)
            item.isEnabled = isLocal
            sub.addItem(item)
        }
        newItem.submenu = sub
        newItem.isEnabled = outsideArchive
        menu.addItem(newItem)
    }

    /// Adds the "Open in …" submenu with the installed development tools (Claude Code, Codex, VS Code, …).
    ///
    /// Without installed tools the entry is omitted.
    private func appendOpenInToolsItem(to menu: NSMenu) {
        guard !parent.devTools.isEmpty else { return }
        let openInItem = NSMenuItem(title: String(localized: "Open in …"), action: nil, keyEquivalent: "")
        openInItem.image = Self.menuSymbol("chevron.left.forwardslash.chevron.right")
        let toolsMenu = NSMenu()
        for tool in parent.devTools {
            let item = NSMenuItem(title: tool.title, action: #selector(contextOpenInTool(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tool.id
            toolsMenu.addItem(item)
        }
        openInItem.submenu = toolsMenu
        openInItem.isEnabled = !parent.isInArchive && !parent.isRemote
        menu.addItem(openInItem)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Fill the "Open With" submenu only when it expands. Its LaunchServices
        // and icon queries would otherwise run on every right-click and
        // briefly freeze the menu on slow or network volumes.
        if menu === openWithSubmenu {
            populateOpenWithSubmenu(menu)
            return
        }
        // The table opens its menu only on a right-click; it never takes the
        // keyboard focus. No clicked row means the empty area below the rows.
        // ".." gets the folder menu too: it is never marked, and the item menu
        // would clear the marks and offer only disabled commands.
        guard let clickedRow = tableView?.clickedRow, clickedRow >= 0,
              clickedRow < parent.items.count,
              !parent.items[clickedRow].isParentEntry else {
            contextClickedItemID = nil
            contextSelectedIDs = nil
            fillFolderMenu(menu)
            return
        }
        prepareContextSelection()
        menu.removeAllItems()
        // Inside an archive the panel only navigates and copies out (F5): only
        // "Open" and "Reveal in Finder" work there. On a remote server, local-only
        // commands (Finder, clipboard, compress, duplicate, Terminal, tools) are
        // disabled and delete is labelled "Delete" (permanent, no Trash).
        let outsideArchive = !parent.isInArchive
        let isLocal = outsideArchive && !parent.isRemote

        // Local file/folder URLs of the context selection — basis for "Open"/
        // "Open with". Remote (sftp://) and virtual archive entries have
        // no local file → excluded.
        contextLocalFileURLs = contextItems
            .filter { !$0.isParentEntry && !$0.isRemote && !$0.isArchiveEntry && $0.url.isFileURL }
            .map(\.url)

        // ── New ▸ (folder + file templates) ──
        appendNewSubmenu(to: menu)
        menu.addItem(.separator())

        // ── Open / Open with (like in Finder) ──
        let openItem = NSMenuItem(title: String(localized: "Open"), action: #selector(contextOpen(_:)), keyEquivalent: "")
        openItem.target = self
        openItem.image = Self.menuSymbol("arrow.up.forward.app")
        openItem.isEnabled = hasContextItem
        menu.addItem(openItem)

        let openWithItem = NSMenuItem(title: String(localized: "Open With"), action: nil, keyEquivalent: "")
        openWithItem.image = Self.menuSymbol("square.grid.2x2")
        if contextLocalFileURLs.isEmpty {
            openWithItem.isEnabled = false   // no local file in the selection
        } else {
            let submenu = NSMenu()
            submenu.delegate = self          // populated lazily via populateOpenWithSubmenu
            openWithItem.submenu = submenu
            openWithSubmenu = submenu
        }
        menu.addItem(openWithItem)

        menu.addItem(.separator())

        let renameItem = NSMenuItem(title: String(localized: "Rename"), action: #selector(contextRename(_:)), keyEquivalent: "")
        renameItem.target = self
        renameItem.image = Self.menuSymbol("pencil")
        renameItem.isEnabled = canRenameContextItem && outsideArchive
        menu.addItem(renameItem)

        let copyNameItem = NSMenuItem(title: String(localized: "Copy Name"), action: #selector(contextCopyName(_:)), keyEquivalent: "")
        copyNameItem.target = self
        copyNameItem.image = Self.menuSymbol("textformat")
        copyNameItem.isEnabled = hasContextItem && outsideArchive
        menu.addItem(copyNameItem)

        let copyNameAndPathItem = NSMenuItem(title: String(localized: "Copy Name + Path"), action: #selector(contextCopyNameAndPath(_:)), keyEquivalent: "")
        copyNameAndPathItem.target = self
        copyNameAndPathItem.image = Self.menuSymbol("doc.on.doc")
        copyNameAndPathItem.isEnabled = hasContextItem && outsideArchive
        menu.addItem(copyNameAndPathItem)

        let revealItem = NSMenuItem(title: String(localized: "Show in Enclosing Folder"), action: #selector(contextRevealInFolder(_:)), keyEquivalent: "")
        revealItem.target = self
        revealItem.image = Self.menuSymbol("arrow.right.circle")
        revealItem.isEnabled = canRevealContextItem
        menu.addItem(revealItem)

        let duplicateItem = NSMenuItem(title: String(localized: "Duplicate"), action: #selector(contextDuplicate(_:)), keyEquivalent: "d")
        duplicateItem.keyEquivalentModifierMask = [.command]
        duplicateItem.target = self
        duplicateItem.image = Self.menuSymbol("plus.square.on.square")
        duplicateItem.isEnabled = hasContextItem && isLocal
        menu.addItem(duplicateItem)

        let revealInFinderItem = NSMenuItem(title: String(localized: "Reveal in Finder"), action: #selector(contextRevealInFinder(_:)), keyEquivalent: "i")
        revealInFinderItem.keyEquivalentModifierMask = [.command]
        revealInFinderItem.target = self
        revealInFinderItem.image = Self.menuSymbol("macwindow")
        revealInFinderItem.isEnabled = !parent.isRemote
        menu.addItem(revealInFinderItem)

        let getInfoItem = NSMenuItem(title: String(localized: "Get Info"), action: #selector(contextGetInfo(_:)), keyEquivalent: "")
        getInfoItem.target = self
        getInfoItem.image = Self.menuSymbol("info.circle")
        getInfoItem.isEnabled = isLocal
        menu.addItem(getInfoItem)

        menu.addItem(.separator())

        let packArchiveItem = NSMenuItem(title: String(localized: "Compress (ZIP) …"), action: #selector(contextPackArchive(_:)), keyEquivalent: "")
        packArchiveItem.target = self
        packArchiveItem.image = Self.menuSymbol("archivebox")
        packArchiveItem.isEnabled = hasContextItem && isLocal
        menu.addItem(packArchiveItem)
        if canExtractContextItem {
            let extractArchiveItem = NSMenuItem(title: String(localized: "Extract"), action: #selector(contextExtractArchive(_:)), keyEquivalent: "")
            extractArchiveItem.target = self
            extractArchiveItem.image = Self.menuSymbol("shippingbox")
            menu.addItem(extractArchiveItem)
        }

        menu.addItem(.separator())

        let terminalItem = NSMenuItem(title: String(localized: "Open Terminal Here"), action: #selector(contextTerminalHere(_:)), keyEquivalent: "")
        terminalItem.target = self
        terminalItem.image = Self.menuSymbol("terminal")
        terminalItem.isEnabled = isLocal
        menu.addItem(terminalItem)

        appendOpenInToolsItem(to: menu)

        // File clipboard section — cut / copy / paste /
        // delete. Mirrors the menu bar's Edit menu.
        menu.addItem(.separator())

        let cutItem = NSMenuItem(title: String(localized: "Cut"), action: #selector(contextCut(_:)), keyEquivalent: "x")
        cutItem.keyEquivalentModifierMask = [.command]
        cutItem.target = self
        cutItem.image = Self.menuSymbol("scissors")
        cutItem.isEnabled = hasContextItem && isLocal
        menu.addItem(cutItem)

        let copyItem = NSMenuItem(title: String(localized: "Copy"), action: #selector(contextCopy(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.target = self
        copyItem.image = Self.menuSymbol("doc.on.doc")
        copyItem.isEnabled = hasContextItem && isLocal
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: String(localized: "Paste"), action: #selector(contextPaste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = [.command]
        pasteItem.target = self
        pasteItem.image = Self.menuSymbol("doc.on.clipboard")
        pasteItem.isEnabled = isLocal
        menu.addItem(pasteItem)

        appendDeleteItem(to: menu)
    }

    private func appendDeleteItem(to menu: NSMenu) {
        let targets = contextItems
        let useDelete = parent.isRemote || targets.contains(where: \.volumeMayLackTrash)
        let deleteTitle = useDelete ? String(localized: "Delete") : String(localized: "Move to Trash")
        let deleteItem = NSMenuItem(title: deleteTitle, action: #selector(contextDelete(_:)),
                                    keyEquivalent: String(Character(UnicodeScalar(NSDeleteCharacter)!)))
        deleteItem.keyEquivalentModifierMask = [.command]   // matches the Edit-menu ⌘⌫
        deleteItem.target = self
        deleteItem.image = Self.menuSymbol("trash")
        deleteItem.isEnabled = !targets.isEmpty && !parent.isInArchive
        menu.addItem(deleteItem)
    }

    /// SF Symbol as a uniformly sized menu icon (Finder style).
    private static func menuSymbol(_ name: String) -> NSImage? {
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        img.size = NSSize(width: 15, height: 15)
        return img
    }

    /// Fills the "Open With" submenu when it expands (see `menuNeedsUpdate(_:)`).
    ///
    /// It offers only apps that can open every selected file. Otherwise, with
    /// mixed types, an app could get files it does not understand. The first
    /// file's default app comes first, the others alphabetically, then "Other …".
    private func populateOpenWithSubmenu(_ submenu: NSMenu) {
        submenu.removeAllItems()
        let urls = contextLocalFileURLs
        let ws = NSWorkspace.shared
        var apps: [(url: URL, name: String)] = []
        if let primary = urls.first {
            var common = Set(ws.urlsForApplications(toOpen: primary).map(\.standardizedFileURL))
            for url in urls.dropFirst() {
                common.formIntersection(ws.urlsForApplications(toOpen: url).map(\.standardizedFileURL))
            }
            let defaultApp = ws.urlForApplication(toOpen: primary)?.standardizedFileURL
            // LaunchServices registers EVERY on-disk copy it has ever seen, so
            // a build copy next to the installed app shows the same program
            // twice. Collapse copies that share a bundle identifier.
            let unique = NativeFileTableView.preferredAppCopies(
                from: Array(common), defaultApp: defaultApp)
            apps = unique
                .map { (url: $0, name: FileManager.default.displayName(atPath: $0.path)) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if let def = defaultApp, let idx = apps.firstIndex(where: { $0.url == def }) {
                let d = apps.remove(at: idx); apps.insert(d, at: 0)
            }
            for app in apps {
                let isDefault = app.url == defaultApp
                let item = NSMenuItem(title: isDefault ? String(localized: "\(app.name) (Default)") : app.name,
                                      action: #selector(openWithApp(_:)), keyEquivalent: "")
                item.target = self
                let icon = ws.icon(forFile: app.url.path)
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
                item.representedObject = app.url
                submenu.addItem(item)
            }
        }
        if !apps.isEmpty { submenu.addItem(.separator()) }
        let other = NSMenuItem(title: String(localized: "Other …"), action: #selector(openWithOther(_:)), keyEquivalent: "")
        other.target = self
        other.image = Self.menuSymbol("ellipsis.circle")
        submenu.addItem(other)
    }

    @objc private func contextOpen(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        if contextLocalFileURLs.count > 1 {
            // Multi-selection: open all local files with their default app.
            for url in contextLocalFileURLs { NSWorkspace.shared.open(url) }
        } else {
            // Single item (incl. folder): like double-click — navigate/open.
            parent.onDoubleClick()
        }
    }

    @objc private func openWithApp(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL, !contextLocalFileURLs.isEmpty else { return }
        openContextFiles(with: appURL)
    }

    @objc private func openWithOther(_ sender: NSMenuItem) {
        guard !contextLocalFileURLs.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Open")
        panel.message = String(localized: "Choose an application to open the selection")
        guard panel.runModal() == .OK, let appURL = panel.url else { return }
        openContextFiles(with: appURL)
    }

    /// Opens the context files with `appURL`; reports a failure as a
    /// sheet (instead of silently swallowing it).
    private func openContextFiles(with appURL: URL) {
        NSWorkspace.shared.open(contextLocalFileURLs, withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async { self?.presentOpenError(error, appURL: appURL) }
        }
    }

    private func presentOpenError(_ error: Error, appURL: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let appName = FileManager.default.displayName(atPath: appURL.path)
        alert.messageText = String(localized: "Could not open with \(appName)")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        // A sheet, not runModal: it avoids the key-window issues with the
        // key catcher on macOS 15+ (see `AppViewModel.presentSheetAlert`).
        if let window = tableView?.window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    @objc private func contextTerminalHere(_ sender: NSMenuItem) {
        parent.onActivate()
        parent.onContextTerminalHere()
    }

    @objc private func contextOpenInTool(_ sender: NSMenuItem) {
        parent.onActivate()
        guard let id = sender.representedObject as? String else { return }
        parent.onContextOpenInTool(id)
    }

    @objc private func contextNewFolder(_ sender: NSMenuItem) {
        parent.onActivate()
        parent.onContextNewFolder()
    }

    @objc private func contextNewFile(_ sender: NSMenuItem) {
        parent.onActivate()
        guard let template = sender.representedObject as? FileTemplate else { return }
        parent.onContextNewFile(template)
    }

    @objc private func contextCut(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextCut()
    }

    @objc private func contextCopy(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextCopy()
    }

    @objc private func contextPaste(_ sender: NSMenuItem) {
        parent.onActivate()
        parent.onContextPaste()
    }

    @objc private func contextDelete(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextDelete()
    }

    @objc private func contextRename(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextRename()
    }

    @objc private func contextCopyName(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextCopyName()
    }

    @objc private func contextCopyNameAndPath(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextCopyNameAndPath()
    }

    @objc private func contextRevealInFolder(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextRevealInFolder()
    }

    @objc private func contextDuplicate(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextDuplicate()
    }

    @objc private func contextRevealInFinder(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextRevealInFinder()
    }

    @objc private func contextGetInfo(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextGetInfo()
    }

    @objc private func contextPackArchive(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextPackArchive()
    }

    @objc private func contextExtractArchive(_ sender: NSMenuItem) {
        guard applySnapshottedContextSelection() else { return }
        parent.onContextExtractArchive()
    }

    /// Context-menu items from the CLICKED row — `parent` is a stale SwiftUI
    /// snapshot, so cursor/selection there predate the right-click.
    private var contextItems: [FileItem] {
        guard let tableView, tableView.clickedRow >= 0, tableView.clickedRow < parent.items.count
        else { return parent.selectedOrCursorContextItems }
        let clicked = parent.items[tableView.clickedRow]
        guard !clicked.isParentEntry else { return [] }
        guard parent.selection.contains(clicked.id) else { return [clicked] }
        return parent.items.filter { parent.selection.contains($0.id) && !$0.isParentEntry }
    }

    private var hasContextItem: Bool { !contextItems.isEmpty }

    /// Only offer unpacking when exactly ONE local, supported archive
    /// is in context; an archive inside an archive must be copied out first.
    private var canExtractContextItem: Bool {
        guard contextItems.count == 1,
              let item = contextItems.first,
              !item.isDirectoryLike, !item.isRemote, !item.isArchiveEntry else { return false }
        return ArchiveService.isSupported(item.url)
    }

    private var canRenameContextItem: Bool { contextItems.count == 1 }

    private var canRevealContextItem: Bool {
        guard contextItems.count == 1,
              let item = contextItems.first else { return false }
        return item.isRecursiveSearchResult
    }

    /// Builds the menu for a right-click below the rows or on "..": folder commands only.
    ///
    /// No item command appears here, so nothing acts on the cursor row or the
    /// marks by accident.
    func fillFolderMenu(_ menu: NSMenu) {
        parent.onActivate()
        menu.removeAllItems()
        appendNewSubmenu(to: menu)
        menu.addItem(.separator())

        let isLocal = !parent.isInArchive && !parent.isRemote
        let pasteItem = NSMenuItem(title: String(localized: "Paste"), action: #selector(contextPaste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = [.command]
        pasteItem.target = self
        pasteItem.image = Self.menuSymbol("doc.on.clipboard")
        pasteItem.isEnabled = isLocal
        menu.addItem(pasteItem)
        menu.addItem(.separator())

        let terminalItem = NSMenuItem(title: String(localized: "Open Terminal Here"), action: #selector(contextTerminalHere(_:)), keyEquivalent: "")
        terminalItem.target = self
        terminalItem.image = Self.menuSymbol("terminal")
        terminalItem.isEnabled = isLocal
        menu.addItem(terminalItem)
        appendOpenInToolsItem(to: menu)
        menu.addItem(.separator())

        let sortItem = NSMenuItem(title: String(localized: "Sort By"), action: nil, keyEquivalent: "")
        sortItem.image = Self.menuSymbol("arrow.up.arrow.down")
        let sortMenu = NSMenu()
        let keys: [(PanelSortKey, String)] = [(.name, String(localized: "Name")), (.fileType, String(localized: "Kind")),
                                              (.modificationDate, String(localized: "Date Modified")),
                                              (.size, String(localized: "Size"))]
        for (key, title) in keys {
            let item = NSMenuItem(title: title, action: #selector(contextSort(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = parent.sortKey == key ? .on : .off
            sortMenu.addItem(item)
        }
        sortItem.submenu = sortMenu
        menu.addItem(sortItem)
    }

    @objc private func contextSort(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? PanelSortKey else { return }
        parent.onActivate()
        parent.onSort(key)
    }

    private func prepareContextSelection() {
        guard let tableView else { return }
        parent.onActivate()
        let row = tableView.clickedRow
        guard row >= 0, row < parent.items.count else {
            contextClickedItemID = nil
            contextSelectedIDs = nil
            return
        }
        let item = parent.items[row]
        contextClickedItemID = item.id
        parent.onCursor(item.id)

        // A right-click should move the commander cursor, but it must not leave
        // a second persistent NSTableView/model selection behind. If the row is
        // already part of an explicit multi-selection, keep that selection for
        // batch actions; otherwise clear selection so actions target the cursor.
        if parent.selection.contains(item.id) {
            contextSelectedIDs = parent.selection
        } else {
            contextSelectedIDs = nil
            parent.onSelection([])
            isSyncingSelection = true
            tableView.deselectAll(nil)
            isSyncingSelection = false
        }
        updateVisibleRowViews()
    }

    /// Re-applies the item identity snapshotted when the context menu opened.
    ///
    /// Never re-indexes `parent.items[tableView.clickedRow]`: a live reload or
    /// sort while the menu is open can move another file onto that row index,
    /// which would otherwise send destructive commands (e.g. Delete) to the
    /// wrong file. Returns `false` if the original target is no longer listed.
    private func applySnapshottedContextSelection() -> Bool {
        guard let clickedID = contextClickedItemID else { return false }
        let visibleIDs = Set(parent.items.map(\.id))
        guard visibleIDs.contains(clickedID) else { return false }
        parent.onActivate()
        parent.onCursor(clickedID)
        if let selectedIDs = contextSelectedIDs {
            let surviving = selectedIDs.intersection(visibleIDs)
            guard !surviving.isEmpty else { return false }
            parent.onSelection(surviving)
        } else if !parent.selection.isEmpty {
            parent.onSelection([])
        }
        updateVisibleRowViews()
        return true
    }
}
