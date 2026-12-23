import AppKit
import Foundation

extension AppViewModel {
    /// Returns a resolver that asks the user about each conflict in a sheet.
    ///
    /// The choices are Overwrite (Merge for folders), Skip and Rename,
    /// optionally for all further conflicts. Cancel makes the resolver return
    /// `nil`, which cancels the whole operation. The metadata of both items is
    /// read from their actual backend. A failed read shows an error and also
    /// returns `nil`, instead of showing "file, 0 bytes".
    ///
    /// - Parameter mergeSkipsUnchanged: Whether the operation's folder merge
    ///   leaves unchanged files in place — `true` only for local copies
    ///   (`mergeCopy`, ADR 0019); moves and remote uploads replace them. Decides
    ///   the merge text of the dialog.
    func makeConflictResolver(mergeSkipsUnchanged: Bool) -> FileOperationService.ConflictResolver {
        { [weak self] src, dst in
            do {
                async let source = ConflictItemMetadata.read(at: src,
                    followingLocalDirectoryLinks: RemoteLocation.isRemote(dst))
                async let destination = ConflictItemMetadata.read(at: dst)
                let (sourceInfo, destinationInfo) = try await (source, destination)
                try Task.checkCancellation()
                let (alert, checkbox) = Self.makeConflictAlert(destinationURL: dst, source: sourceInfo, destination: destinationInfo,
                                                               mergeSkipsUnchanged: mergeSkipsUnchanged)
                let response = await Self.presentSheetAlert(alert)
                try Task.checkCancellation()
                let applyToAll = checkbox.state == .on
                switch response {
                case .alertFirstButtonReturn where alert.buttons.first?.isEnabled == true:
                    return FileOperationConflictDecision(resolution: .overwrite, applyToAll: applyToAll)
                case .alertSecondButtonReturn:
                    return FileOperationConflictDecision(resolution: .skip, applyToAll: applyToAll)
                case .alertThirdButtonReturn:
                    return FileOperationConflictDecision(resolution: .rename, applyToAll: applyToAll)
                default: return nil
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { self?.showError(error) }
                return nil
            }
        }
    }

    /// Builds the conflict alert without showing it.
    ///
    /// Tests can check remote metadata and button protection without a modal
    /// UI and without restoring the user's panels or connections. The buttons
    /// are, in this order: Overwrite or Merge, Skip, Rename, Cancel. The
    /// resolver relies on that order.
    ///
    /// - Parameters:
    ///   - destinationURL: The existing destination item.
    ///   - source: Metadata of the source item.
    ///   - destination: Metadata of the destination item.
    ///   - mergeSkipsUnchanged: See ``makeConflictResolver(mergeSkipsUnchanged:)``.
    /// - Returns: The alert and its "Apply to all further conflicts" checkbox.
    static func makeConflictAlert(destinationURL: URL, source: ConflictItemMetadata,
                                  destination: ConflictItemMetadata,
                                  mergeSkipsUnchanged: Bool = false) -> (NSAlert, NSButton) {
        let plan = ConflictPromptPlan.plan(srcIsDir: source.isDirectory, dstIsDir: destination.isDirectory,
            dstHasTrash: destination.hasTrash,
            dstIsRemoteDirectoryLink: RemoteLocation.isRemote(destinationURL) && destination.isDirectory && destination.isSymbolicLink,
            dstIsNewer: FileOperationService.isNewer(destination.modificationDate, than: source.modificationDate),
            mergeSkipsUnchanged: mergeSkipsUnchanged)
        let alert = NSAlert()
        alert.alertStyle = .warning
        let conflictName = destinationURL.lastPathComponent
        alert.messageText = plan.messageKind == .folderExists
            ? String(localized: "Folder already exists: \(conflictName)")
            : String(localized: "File already exists: \(conflictName)")
        alert.informativeText = plan.informativeText(details: ConflictPromptPlan.detailsText(
            srcSize: source.size, srcMtime: source.modificationDate,
            dstSize: destination.size, dstMtime: destination.modificationDate,
            srcIsDir: source.isDirectory, dstIsDir: destination.isDirectory))

        let overwrite = alert.addButton(withTitle: plan.confirmTitle)
        overwrite.hasDestructiveAction = plan.confirmIsDestructive
        overwrite.isEnabled = !plan.confirmIsDisabled
        let skip = alert.addButton(withTitle: String(localized: "Skip"))
        let rename = alert.addButton(withTitle: String(localized: "Rename"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        if plan.defaultIsSkip {
            // A newer destination file: Return skips, Overwrite needs ⌘O.
            overwrite.keyEquivalent = "o"
            overwrite.keyEquivalentModifierMask = [.command]
            skip.keyEquivalent = "\r"
        } else {
            skip.keyEquivalent = "s"
            skip.keyEquivalentModifierMask = [.command]
        }
        rename.keyEquivalent = "u"
        rename.keyEquivalentModifierMask = [.command]
        cancel.keyEquivalent = "\u{1b}"
        let checkbox = NSButton(checkboxWithTitle: String(localized: "Apply to all further conflicts"), target: nil, action: nil)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.sizeToFit()
        alert.accessoryView = checkbox
        return (alert, checkbox)
    }
}
