// Clipboard copy/cut/paste (incl. the cut-marker protocol) and
// drag-and-drop copy, split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    /// Copies files dropped onto a panel, or moves them when ⌘ was held.
    ///
    /// A panel that shows an archive or a server refuses the drop with a status
    /// message.
    ///
    /// - Parameters:
    ///   - urls: The dropped file URLs.
    ///   - side: The panel that received the drop.
    ///   - folder: The folder row they were dropped on; `nil` for the panel's
    ///     current folder.
    ///   - move: Whether ⌘ was held at drop time.
    ///   - sourceSide: The panel the drag started in; `nil` for a drag from
    ///     outside the panels (Finder) or from a source that does not say.
    func copyDroppedFiles(_ urls: [URL], to side: PanelSide, folder: URL? = nil, move: Bool = false,
                          from sourceSide: PanelSide? = nil) {
        guard !commandsBlockedBySheet else { return }
        // A drag that ends on the background of its own panel is no copy
        // request: in a recursive search, a slightly nudged hit from a
        // subfolder would land in the search root. The table refuses such a
        // drop itself (`CommanderTableView.dropTarget`); the tile view
        // reports its source.
        if folder == nil, sourceSide == side { return }
        activate(side)
        let targetPanel = side == .left ? left : right
        guard !targetPanel.isInArchive else {
            statusMessage = String(localized: "Nothing can be dropped into an archive (read-only)")
            return
        }
        // A server panel has no drop route. Without this guard the drop would
        // reach the local copy engine, which reads the server URL's path as a
        // local path of the same name.
        guard !targetPanel.isRemote else {
            statusMessage = String(localized: "Dropping onto a server is not available yet — use F5 to copy")
            return
        }
        // Sources from an archive panel are virtual archive:// URLs — those
        // never land here as a file URL (drag-out is disabled), but
        // filter them out defensively.
        let urls = urls.filter { !ArchiveLocation.isArchive($0) }
        guard !urls.isEmpty else { return }
        let destination = folder ?? targetPanel.currentURL
        let sources = urls.filter {
            $0.deletingLastPathComponent().standardizedFileURL.path != destination.standardizedFileURL.path
        }
        guard !sources.isEmpty else {
            statusMessage = move
                ? String(localized: "Already in the destination folder – nothing moved")
                : String(localized: "Already in the destination folder – nothing copied")
            return
        }
        let operations = self.operations
        let resolver = makeConflictResolver(mergeSkipsUnchanged: !move)
        runAsyncOperation(
            kind: move ? .move : .copy,
            destinationName: destination.lastPathComponent,
            operation: { progress in
                move
                    ? try await operations.move(urls: sources, to: destination,
                                                progress: progress, conflictResolver: resolver)
                    : try await operations.copy(urls: sources, to: destination,
                                                progress: progress, conflictResolver: resolver)
            },
            successMessage: { count in
                // A move across volumes copies first, so it has the same notes as a copy.
                (move ? String(localized: "Moved: \(count) items") : String(localized: "Copied: \(count) items"))
                    + Self.skippedEntriesSuffix(operations)
            },
            completion: { [weak self] in
                // A move empties the source panel too; a folder-row target
                // changes the size/date shown in the target panel.
                self?.left.reload()
                self?.right.reload()
            }
        )
    }

    /// Private pasteboard type that marks a cut.
    ///
    /// Any later pasteboard write, by this or another app, removes it. A paste
    /// therefore moves only while our cut is still on the pasteboard.
    private static let cutMarkerType = NSPasteboard.PasteboardType(
        "io.github.sudocommander.SudoCommander.cut-marker"
    )

    /// Puts the selected files on the pasteboard (⌘C); not in a server or archive panel.
    func copyToClipboard() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Download remote files with F5")
            return
        }
        guard !activePanel.isInArchive else {
            statusMessage = String(localized: "From an archive, please copy out with F5 (clipboard not possible)")
            return
        }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { $0.url as NSURL })
        // No cut marker on copy
        statusMessage = String(localized: "Copied to clipboard: \(items.count) items")
    }

    /// Puts the selected files on the pasteboard with the cut marker (⌘X).
    func cutToClipboard() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Cut is not available in a remote panel")
            return
        }
        guard !activePanel.isInArchive else {
            statusMessage = String(localized: "Not possible in an archive (read-only)")
            return
        }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { $0.url as NSURL })
        // Write cut marker — removed on the next clearContents() or
        // on the next external pasteboard write.
        pasteboard.setString("1", forType: Self.cutMarkerType)
        statusMessage = String(localized: "Cut: \(items.count) items")
    }

    /// Pastes the files on the pasteboard into the active panel's folder (⌘V): a move after a cut, otherwise a copy.
    func pasteFromClipboard() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Paste is not available in a remote panel; use F5")
            return
        }
        guard !activePanel.isInArchive else {
            statusMessage = String(localized: "Nothing can be pasted into an archive (read-only)")
            return
        }
        let pasteboard = NSPasteboard.general
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            statusMessage = String(localized: "Clipboard contains no files")
            return
        }
        let destination = activePanel.currentURL
        // Cut only if the app-private marker is still there.
        let isCut = pasteboard.types?.contains(Self.cutMarkerType) ?? false
        let sources = urls.filter {
            $0.deletingLastPathComponent().standardizedFileURL.path != destination.standardizedFileURL.path
        }
        guard !sources.isEmpty else {
            statusMessage = String(localized: "Already in the destination folder – nothing pasted")
            return
        }
        let operations = self.operations
        let resolver = makeConflictResolver(mergeSkipsUnchanged: !isCut)
        if isCut {
            // Clear the pasteboard, and with it the cut marker, only after full
            // success. On a partial failure `move` throws
            // `FileOperationBatchError`, so `successMessage` does not run and
            // `movedAll` stays false. The cut can then be retried.
            var movedAll = false
            let expectedChangeCount = pasteboard.changeCount
            runAsyncOperation(
                kind: .move,
                destinationName: destination.lastPathComponent,
                operation: { progress in
                    try await operations.move(
                        urls: sources,
                        to: destination,
                        progress: progress,
                        conflictResolver: resolver
                    )
                },
                successMessage: { count in
                    movedAll = true
                    return String(localized: "Moved: \(count) items") + Self.skippedEntriesSuffix(operations)
                },
                completion: { [weak self] in
                    // Clear the pasteboard only if nothing else replaced it while moving.
                    if movedAll, pasteboard.changeCount == expectedChangeCount {
                        pasteboard.clearContents()
                    }
                    self?.left.reload()
                    self?.right.reload()
                }
            )
        } else {
            runAsyncOperation(
                kind: .copy,
                destinationName: destination.lastPathComponent,
                operation: { progress in
                    try await operations.copy(
                        urls: sources,
                        to: destination,
                        progress: progress,
                        conflictResolver: resolver
                    )
                },
                successMessage: { count in
                    String(localized: "Pasted: \(count) items") + Self.skippedEntriesSuffix(operations)
                },
                completion: { [weak self] in
                    // Reload both panels: the user may switch panels during
                    // the copy, and the destination panel must not stay stale.
                    self?.left.reload()
                    self?.right.reload()
                }
            )
        }
    }
}
