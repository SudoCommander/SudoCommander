import AppKit

/// NSTableView subclass whose left clicks bypass AppKit's native selection.
///
/// A custom handler gets the clicks; cursor and marks come from the model. The
/// view is also a drag source and a drop target: it copies files (⌘: moves)
/// between the panels, from other apps and into folder rows.
final class CommanderTableView: NSTableView {
    /// Called when a left mouse-down turns out to be a click: (row or -1,
    /// modifier flags, click count).
    var onRowMouseDown: ((Int, NSEvent.ModifierFlags, Int) -> Void)?
    /// Called when a left mouse-down on a row turns into a drag gesture.
    var onBeginRowDrag: ((Int, NSEvent) -> Void)?
    /// Called when file URLs are dropped onto the table: (files, folder row
    /// under the pointer or nil for the current folder, move requested).
    var onDropFiles: (([URL], URL?, Bool) -> Void)?
    /// Local folder shown in `row`, or nil — a drop onto it goes inside.
    var dropFolderForRow: ((Int) -> URL?)?
    private var highlightedDropRow: Int?
    /// Move badge currently shown on the dragged images (nil = untouched).
    private var shownMoveBadge: Bool?

    override func mouseDown(with event: NSEvent) {
        // A Control-click is a context-menu gesture — let AppKit handle it.
        guard !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        // Clicking the file list ends any active search-field editing, so
        // keyboard commands (F-keys, arrows, Space) reach the commander again.
        if let window, window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
        let startPoint = convert(event.locationInWindow, from: nil)
        let row = self.row(at: startPoint)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let clickCount = event.clickCount
        // ⌘ and ⇧ clicks mark; ⌘ held while the pointer moves starts a
        // move drag (FolderDropPolicy).
        let canDrag = row >= 0 && clickCount == 1
            && (modifiers.isDisjoint(with: [.command, .shift]) || FolderDropPolicy.wantsMove(modifiers))

        // Track the gesture: a sufficient move starts a file drag, otherwise it
        // stays a click. Click handling runs on mouse-up so a drag never clears
        // the marks first.
        let dragThreshold: CGFloat = 4
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            guard canDrag else { continue }
            let movedPoint = convert(next.locationInWindow, from: nil)
            if abs(movedPoint.x - startPoint.x) > dragThreshold
                || abs(movedPoint.y - startPoint.y) > dragThreshold {
                onBeginRowDrag?(row, event)
                return
            }
        }
        onRowMouseDown?(row, modifiers, clickCount)
        // No super call: native selection is fully replaced by the handler.
    }

    // MARK: - Drag source

    /// Inside the app a drag may copy or move (⌘ at drop time moves); other
    /// apps (Finder) only ever get a copy offer.
    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move, .generic] : .copy
    }

    // MARK: - Drop target

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropFeedback(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropFeedback(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropHighlight(row: nil)
        if let sender { setMoveBadge(false, on: sender) }
        shownMoveBadge = nil
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropHighlight(row: nil)
        shownMoveBadge = nil
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard dropTarget(for: sender) != nil else { return false }
        let move = FolderDropPolicy.moveRequested(sender)
        return !FolderDropPolicy.feedback(wantsMove: move, sourceMask: sender.draggingSourceOperationMask).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropHighlight(row: nil)
        guard let target = dropTarget(for: sender) else { return false }
        let move = FolderDropPolicy.moveRequested(sender)
        guard !FolderDropPolicy.feedback(wantsMove: move, sourceMask: sender.draggingSourceOperationMask).isEmpty else {
            return false
        }
        onDropFiles?(target.urls, target.folder, move)
        return true
    }

    private func updateDropFeedback(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let target = dropTarget(for: sender) else {
            setDropHighlight(row: nil)
            setMoveBadge(false, on: sender)
            return []
        }
        let move = FolderDropPolicy.moveRequested(sender)
        let operation = FolderDropPolicy.feedback(wantsMove: move, sourceMask: sender.draggingSourceOperationMask)
        guard !operation.isEmpty else {
            setDropHighlight(row: nil)
            setMoveBadge(false, on: sender)
            return []
        }
        setDropHighlight(row: target.folder != nil ? target.row : nil, move: move)
        setMoveBadge(move, on: sender)
        return operation
    }

    /// macOS shows no cursor badge for a move, so the dragged file icons get a
    /// "−" badge while ⌘ is held (a copy keeps the system "+").
    private func setMoveBadge(_ move: Bool, on sender: NSDraggingInfo) {
        guard shownMoveBadge != move else { return }
        shownMoveBadge = move
        sender.enumerateDraggingItems(
            options: [], for: self, classes: [NSURL.self],
            searchOptions: [.urlReadingFileURLsOnly: true]
        ) { item, _, _ in
            guard let url = item.item as? URL else { return }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            item.setDraggingFrame(item.draggingFrame,
                                  contents: move ? FolderDropPolicy.moveBadged(icon) : icon)
        }
    }

    /// Dropped files plus the folder row under the pointer, if any.
    ///
    /// `nil` if the drag carries no files, or if it comes from this very table
    /// and is not over a folder row (a panel dropped onto its own listing).
    private func dropTarget(for sender: NSDraggingInfo) -> (urls: [URL], folder: URL?, row: Int)? {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        guard let urls, !urls.isEmpty else { return nil }
        let row = self.row(at: convert(sender.draggingLocation, from: nil))
        let folder = FolderDropPolicy.targetFolder(
            row >= 0 ? dropFolderForRow?(row) : nil, dragged: urls)
        if folder == nil, let source = sender.draggingSource as? CommanderTableView, source === self {
            return nil
        }
        return (urls, folder, row)
    }

    private func setDropHighlight(row: Int?, move: Bool = false) {
        if row != highlightedDropRow, let old = highlightedDropRow, old < numberOfRows {
            rowView(atRow: old, makeIfNecessary: false)?.isTargetForDropOperation = false
        }
        highlightedDropRow = row
        if let row, row < numberOfRows, let view = rowView(atRow: row, makeIfNecessary: false) {
            (view as? CommanderRowView)?.dropIsMove = move
            view.isTargetForDropOperation = true
        }
    }
}

extension NSTableView {
    /// Horizontal space the table adds around its visible columns: the inset and row
    /// padding of its effective style plus the intercell spacing.
    ///
    /// `.automatic` resolves to `.inset` for the file lists (measured on macOS 26): a
    /// 10-pt inset and 6 pt of row padding on each side, 32 pt in total. The value is
    /// measured instead of hard-coded. The content ends with the last column's rect,
    /// which holds the trailing padding, plus a trailing inset equal to the first
    /// column's offset.
    var horizontalColumnOverhead: CGFloat {
        let visible = tableColumns.indices.filter { !tableColumns[$0].isHidden }
        guard let first = visible.first, let last = visible.last else { return 0 }
        let columnWidths = visible.reduce(CGFloat(0)) { $0 + tableColumns[$1].width }
        return rect(ofColumn: last).maxX + rect(ofColumn: first).minX - columnWidths
    }
}

/// Rules for dropping files onto the file list (unit-tested).
///
/// A drop copies; ⌘ held at drop time moves, as in the Finder. A local folder
/// row under the pointer becomes the destination. All functions are pure
/// except `heldModifiers()` and `moveRequested(_:)`, which read the live
/// keyboard state.
enum FolderDropPolicy {
    /// ⌘ without ⌥ (⌘⌥ is Finder's "make alias" gesture).
    static func wantsMove(_ flags: NSEvent.ModifierFlags) -> Bool {
        let flags = flags.intersection(.deviceIndependentFlagsMask)
        return flags.contains(.command) && !flags.contains(.option)
    }

    /// Whether a drop should move: ⌘ is held, or the source offers move or generic but no copy.
    ///
    /// The system narrows the offered operations that way for a held ⌘. Two
    /// signals, because the keyboard state alone is not reliable during a drag.
    static func moveRequested(_ sender: NSDraggingInfo) -> Bool {
        moveRequested(held: heldModifiers(), sourceMask: sender.draggingSourceOperationMask)
    }

    static func moveRequested(held: NSEvent.ModifierFlags, sourceMask: NSDragOperation) -> Bool {
        if wantsMove(held) { return true }
        return !sourceMask.contains(.copy) && !sourceMask.isDisjoint(with: [.move, .generic])
    }

    /// Modifier keys held right now, read from the keyboard state.
    ///
    /// During a drag `NSEvent.modifierFlags` can be stale: the drag runs outside
    /// this app's event queue (always for a drag from the Finder), so a key
    /// pressed mid-drag is not seen.
    static func heldModifiers() -> NSEvent.ModifierFlags {
        modifierFlags(CGEventSource.flagsState(.combinedSessionState))
    }

    /// CGEventFlags and NSEvent.ModifierFlags share the modifier bit layout.
    static func modifierFlags(_ flags: CGEventFlags) -> NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)).intersection(.deviceIndependentFlagsMask)
    }

    /// `icon` with a red "−" badge in the lower right corner (move drag).
    static func moveBadged(_ icon: NSImage) -> NSImage {
        let size = icon.size.width > 0 ? icon.size : NSSize(width: 32, height: 32)
        return NSImage(size: size, flipped: false) { rect in
            icon.draw(in: rect)
            let side = max(8, rect.width * 0.5)
            let badge = NSRect(x: rect.maxX - side, y: rect.minY, width: side, height: side)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: badge).fill()
            let bar = NSRect(x: badge.minX + side * 0.22, y: badge.midY - side * 0.08,
                             width: side * 0.56, height: max(1, side * 0.16))
            NSColor.white.setFill()
            NSBezierPath(rect: bar).fill()
            return true
        }
    }

    /// Cursor feedback for the drag.
    ///
    /// A move needs the source's consent: `.move`, or `.generic`, to which ⌘
    /// narrows the mask. Otherwise the drop is refused instead of silently copying.
    static func feedback(wantsMove: Bool, sourceMask: NSDragOperation) -> NSDragOperation {
        if wantsMove {
            if sourceMask.contains(.move) { return .move }
            return sourceMask.contains(.generic) ? .generic : []
        }
        if sourceMask.contains(.copy) { return .copy }
        return sourceMask.contains(.generic) ? .generic : []
    }

    /// The folder a drop onto `candidate` goes into, or `nil` for the panel's current folder.
    ///
    /// A folder that is itself dragged is rejected.
    static func targetFolder(_ candidate: URL?, dragged: [URL]) -> URL? {
        guard let candidate, candidate.isFileURL else { return nil }
        let path = candidate.standardizedFileURL.path
        guard !dragged.contains(where: { $0.standardizedFileURL.path == path }) else { return nil }
        return candidate
    }
}
