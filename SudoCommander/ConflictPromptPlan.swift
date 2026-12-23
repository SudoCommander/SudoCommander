import Foundation

// MARK: - Conflict dialog planning (extracted from AppViewModel)
//
// Pure decision core of the copy/move conflict dialog: which combination of
// source kind, destination kind, Trash availability, newer destination file
// and remote folder link produces which message, confirm button and warnings.
// AppViewModel only builds the NSAlert from the returned plan. The WHAT is
// testable here; the HOW (sheet presentation) stays in the view model.

/// What the conflict dialog should present for one name collision.
struct ConflictPromptPlan: Equatable {
    /// Which headline the dialog shows.
    enum MessageKind: Equatable {
        /// "Folder already exists: …"
        case folderExists
        /// "File already exists: …"
        case fileExists
    }

    let messageKind: MessageKind
    /// Localized intro paragraphs shown ABOVE the size/date details
    /// (merge explanation, folder-protection note, no-trash warning …).
    let introParagraphs: [String]
    /// Title of the confirm button ("Merge" / "Overwrite").
    let confirmTitle: String
    /// Red/destructive styling — only when a FILE is irreversibly replaced.
    let confirmIsDestructive: Bool
    /// Whether the confirm button is disabled.
    ///
    /// A file never replaces a folder (folder protection), and a remote folder
    /// link is never merged or overwritten.
    let confirmIsDisabled: Bool
    /// Keyboard hint line matching the confirm verb.
    let keyboardLine: String
    /// Whether Skip, not the confirm button, takes Return.
    ///
    /// Set when the destination file is newer: the safe answer is the default,
    /// and Overwrite moves to ⌘O.
    var defaultIsSkip = false

    /// Decides the dialog layout for one conflict.
    ///
    /// Semantics (merge rules):
    /// - dir→dir MERGES (never deletes the existing folder) → "Merge",
    ///   never destructive; without a Trash an extra warning about replaced files.
    /// - file→dir is REFUSED (folder protection) → confirm disabled.
    /// - file→file / dir→file replace a FILE → destructive styling when the
    ///   destination volume has no Trash (replacement is then final).
    /// - A remote directory symlink as destination is never merged or
    ///   overwritten → confirm disabled.
    ///
    /// - Parameters:
    ///   - srcIsDir: Whether the source is a directory.
    ///   - dstIsDir: Whether the existing destination is a directory.
    ///   - dstHasTrash: Whether the destination volume has a Trash.
    ///   - dstIsRemoteDirectoryLink: Whether the destination is a symlink to a
    ///     directory on a remote server.
    ///   - dstIsNewer: Whether the destination FILE is newer than the source file —
    ///     said first, since the replacement would lose the newer version.
    ///   - mergeSkipsUnchanged: Whether the operation's folder merge leaves
    ///     unchanged files in place (local copy, ADR 0019). Moves and remote
    ///     uploads replace them, so their merge text does not promise it.
    static func plan(srcIsDir: Bool, dstIsDir: Bool, dstHasTrash: Bool,
                     dstIsRemoteDirectoryLink: Bool = false, dstIsNewer: Bool = false,
                     mergeSkipsUnchanged: Bool = false) -> ConflictPromptPlan {
        let mergesDirs = srcIsDir && dstIsDir && !dstIsRemoteDirectoryLink
        let fileOntoDir = dstIsDir && !srcIsDir

        var intro: [String] = []
        if dstIsNewer && !srcIsDir && !dstIsDir {
            intro.append(String(localized: "The file in the destination is newer than the one that would replace it."))
        }
        if dstIsRemoteDirectoryLink {
            intro.append(String(localized:
                "A remote folder symlink is not merged or overwritten — only Skip or Rename is possible."))
        } else if mergesDirs {
            intro.append(mergeSkipsUnchanged
                ? String(localized: """
                    Folders are merged: files with the same name are replaced unless unchanged (same size and \
                    modification date) — you are asked first where the destination file is newer; everything else \
                    (including anything present only in the destination) is preserved.
                    """)
                : String(localized: """
                    Folders are merged: files with the same name are replaced — you are asked first where the \
                    destination file is newer; everything else (including anything present only in the destination) \
                    is preserved.
                    """))
            if !dstHasTrash {
                intro.append(String(localized: "⚠️ Destination without a Trash: files replaced in the process are gone FOR GOOD."))
            }
        } else if fileOntoDir {
            intro.append(String(localized: "An existing folder is never replaced by a file (folder protection) — only Skip or Rename is possible."))
        } else if !dstHasTrash {
            intro.append(String(localized: "⚠️ Caution: the destination has no Trash — the replaced file is gone FOR GOOD."))
        }

        let keepsNewer = dstIsNewer && !srcIsDir && !dstIsDir && !dstIsRemoteDirectoryLink
        return ConflictPromptPlan(
            messageKind: dstIsDir ? .folderExists : .fileExists,
            introParagraphs: intro,
            confirmTitle: mergesDirs
                ? String(localized: "Merge")
                : String(localized: "Overwrite"),
            confirmIsDestructive: !dstHasTrash && !mergesDirs && !fileOntoDir && !dstIsRemoteDirectoryLink,
            confirmIsDisabled: fileOntoDir || dstIsRemoteDirectoryLink,
            keyboardLine: mergesDirs
                ? String(localized: "Keyboard: ↩ Merge · ⌘S Skip · ⌘U Rename · ⎋ Cancel")
                : keepsNewer
                ? String(localized: "Keyboard: ↩ Skip · ⌘O Overwrite · ⌘U Rename · ⎋ Cancel")
                : String(localized: "Keyboard: ↩ Overwrite · ⌘S Skip · ⌘U Rename · ⎋ Cancel"),
            defaultIsSkip: keepsNewer
        )
    }

    /// Formats the source/destination size + mtime block.
    ///
    /// Pure over the injected values — file-system access stays with the
    /// caller. A `nil` value is shown as "?".
    static func detailsText(srcSize: Int64?, srcMtime: Date?, dstSize: Int64?, dstMtime: Date?,
                            srcIsDir: Bool = false, dstIsDir: Bool = false) -> String {
        let sizeFmt = ByteCountFormatter()
        sizeFmt.countStyle = .file
        sizeFmt.allowsNonnumericFormatting = false
        let dateFmt = DateFormatter()
        dateFmt.dateStyle = .short
        dateFmt.timeStyle = .short

        // Folders are not sized here (that would walk the tree before the
        // dialog can appear); they are named as what they are.
        func size(_ bytes: Int64?, isDir: Bool) -> String {
            if isDir { return String(localized: "folder") }
            return bytes.map { sizeFmt.string(fromByteCount: $0) } ?? "?"
        }
        let srcMtimeStr = srcMtime.map { dateFmt.string(from: $0) } ?? "?"
        let dstMtimeStr = dstMtime.map { dateFmt.string(from: $0) } ?? "?"
        let srcSizeStr = size(srcSize, isDir: srcIsDir)
        let dstSizeStr = size(dstSize, isDir: dstIsDir)

        return String(localized: """
        Source: \(srcSizeStr) · \(srcMtimeStr)
        Destination: \(dstSizeStr) · \(dstMtimeStr)
        """)
    }

    /// Assembles the full informative text of the dialog.
    ///
    /// Intro paragraphs, then details, then the keyboard line — exactly the
    /// assembly the dialog shows, separated by blank lines.
    func informativeText(details: String) -> String {
        var parts = introParagraphs
        parts.append(details)
        parts.append(keyboardLine)
        return parts.joined(separator: "\n\n")
    }
}
