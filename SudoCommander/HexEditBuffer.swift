import Foundation
import Darwin

/// The bytes of a file in the hex inspector, editable in overwrite mode.
///
/// Holds the file memory-mapped plus a sparse map of changed bytes. Even very large files open instantly.
/// ``save(keepBackup:)`` writes only the changed bytes back, in place (ADR 0017).
/// Inserting or deleting bytes is deliberately not supported: it would shift every following offset
/// and break most binary formats.
@MainActor
final class HexEditBuffer: ObservableObject {

    /// The column the cursor edits: hex digits or characters.
    enum Column { case hex, ascii }

    /// Why `save(keepBackup:)` refused to write.
    enum SaveError: LocalizedError, Equatable {
        /// Size or modification date differ from when the file was opened or last saved.
        case changedOnDisk
        case notWritable

        var errorDescription: String? {
            switch self {
            case .changedOnDisk:
                return String(localized: "The file was changed by another program since it was opened. Close the view and open it again.")
            case .notWritable:
                return String(localized: "No write permission for this file.")
            }
        }
    }

    /// Identity and modification time of a regular file, read from the name or from an open handle.
    struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: time_t
        let nanos: Int
        let changeSeconds: time_t
        let changeNanos: Int

        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }

        func sameFileAndSize(as other: Self) -> Bool { device == other.device && inode == other.inode && size == other.size }
    }

    /// The original byte is a value, not a pointer back into a file mapping changed by our own write.
    private struct UndoStep {
        let offset: Int
        let previous: UInt8
        let cursor: Int
    }

    struct InterruptedWrite: LocalizedError {
        let backup: URL?
        let requiresReopen: Bool
        let detail: String

        var errorDescription: String? {
            let action = requiresReopen
                ? String(localized: "Writing was interrupted. The file may be partly changed. Close and reopen it before editing.")
                : String(localized:
                    "Writing was interrupted. Some bytes may already be on disk. Review your edits or use Undo before saving again.")
            let copy = backup.map { String(localized: "Recovery copy: \($0.path)") }
            return [action, copy, detail].compactMap { $0 }.joined(separator: "\n")
        }
    }

    /// The file as opened — for a symbolic link, the link itself.
    let url: URL
    /// The file the bytes come from and go to: `url` with symbolic links resolved.
    ///
    /// Stamp and backup must describe this file, not the link (`lstat`).
    /// A dangling link resolves to itself and stays empty.
    let resolvedURL: URL
    /// The file content as opened or last saved.
    private(set) var base: Data
    /// Changed bytes by offset; a byte set back to its original value is removed.
    @Published private(set) var edits: [Int: UInt8] = [:]
    @Published private(set) var cursor = 0
    /// Advances with cursor commands, typing and undo, including when a
    /// boundary or a half-byte edit leaves the offset unchanged. Each such
    /// operation also publishes the cursor, edits or pending nibble.
    private(set) var cursorRevision: UInt = 0
    @Published private(set) var column: Column = .hex
    /// `true` after the first hex digit of a byte; the next digit sets the low nibble.
    @Published private(set) var pendingLowNibble = false
    @Published private var undoSteps: [UndoStep] = []
    private var stamp: FileStamp?
    @Published private(set) var interruptedWrite: InterruptedWrite?
    private let openForUpdate: (URL) throws -> FileHandle
    private let writeRun: (FileHandle, Data) throws -> Void

    /// Opens the file at `url`; an unreadable file gives an empty buffer.
    ///
    /// No error is reported here. Callers report read errors themselves;
    /// the inspector does so when it loads the text (`FileInspectorView.loadText()`).
    init(url: URL, openForUpdate: @escaping (URL) throws -> FileHandle = { try FileHandle(forUpdating: $0) },
         writeRun: @escaping (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) {
        self.url = url
        self.openForUpdate = openForUpdate
        self.writeRun = writeRun
        resolvedURL = url.resolvingSymlinksInPath()
        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        base = isRegular ? ((try? Data(contentsOf: resolvedURL, options: .mappedIfSafe)) ?? Data()) : Data()
        stamp = Self.stamp(of: resolvedURL)
    }

    var count: Int { base.count }
    var isModified: Bool { !edits.isEmpty }
    var canUndo: Bool { !undoSteps.isEmpty }

    func byte(at offset: Int) -> UInt8 {
        edits[offset] ?? base[base.startIndex + offset]
    }

    func isChanged(_ offset: Int) -> Bool { edits[offset] != nil }

    // MARK: - Cursor

    func moveCursor(by delta: Int) {
        setCursor(cursor + delta)
    }

    func toggleColumn() { setCursor(cursor, column: column == .hex ? .ascii : .hex) }

    /// Moves the cursor (clamped to the file) and optionally switches the column.
    func setCursor(_ offset: Int, column newColumn: Column? = nil) {
        guard count > 0 else { return }
        cursorRevision &+= 1
        if pendingLowNibble {
            pruneNoOpUndoStep(at: cursor)
            pendingLowNibble = false
        }
        cursor = min(max(offset, 0), count - 1)
        if let newColumn { column = newColumn }
    }

    // MARK: - Editing

    /// Types one hex digit at the cursor.
    ///
    /// The first digit sets the high nibble. The second sets the low nibble and moves on to the next byte.
    ///
    /// - Returns: `false` if `character` is not a hex digit or the file is empty; nothing changes then.
    @discardableResult
    func typeHexDigit(_ character: Character) -> Bool {
        guard count > 0, let digit = character.hexDigitValue else { return false }
        cursorRevision &+= 1
        let current = byte(at: cursor)
        if pendingLowNibble {
            let value = (current & 0xF0) | UInt8(digit)
            set(value, at: cursor, recordUndo: false)
            // If the byte ends up with the value it had before this edit, drop
            // the high nibble's undo step; otherwise a later ⌘Z seems to do
            // nothing. This is decided only after the second digit: typing 4
            // over 0x41 keeps the value, but a following 2 makes it 0x42.
            pruneNoOpUndoStep(at: cursor)
            pendingLowNibble = false
            if cursor < count - 1 { cursor += 1 }
        } else {
            set(UInt8(digit) << 4 | (current & 0x0F), at: cursor, recordUndo: true)
            pendingLowNibble = true
        }
        return true
    }

    private func pruneNoOpUndoStep(at offset: Int) {
        guard let step = undoSteps.last, step.offset == offset,
              byte(at: offset) == step.previous else { return }
        undoSteps.removeLast()
    }

    /// Overwrites the byte at the cursor with a printable ASCII character and moves on.
    ///
    /// - Returns: `false` for other characters or an empty file; nothing changes then.
    @discardableResult
    func typeCharacter(_ character: Character) -> Bool {
        guard count > 0, let ascii = character.asciiValue, ascii >= 0x20, ascii < 0x7F else { return false }
        cursorRevision &+= 1
        // Typing the byte's current value changes nothing, so it records no undo step.
        set(ascii, at: cursor, recordUndo: ascii != byte(at: cursor))
        pendingLowNibble = false
        if cursor < count - 1 { cursor += 1 }
        return true
    }

    /// Reverts the last changed byte and puts the cursor back there.
    func undo() {
        guard let step = undoSteps.popLast() else { return }
        cursorRevision &+= 1
        set(step.previous, at: step.offset, recordUndo: false)
        cursor = step.cursor
        pendingLowNibble = false
    }

    private func set(_ value: UInt8, at offset: Int, recordUndo: Bool) {
        if recordUndo { undoSteps.append(UndoStep(offset: offset, previous: byte(at: offset), cursor: cursor)) }
        // A byte set back to its original value is no longer a change.
        edits[offset] = value == base[base.startIndex + offset] ? nil : value
    }

    // MARK: - Saving

    /// Whether the file looks like a program (Mach-O) or lies inside an app or
    /// framework bundle — changing it invalidates its code signature.
    var looksLikeProgram: Bool {
        let path = resolvedURL.path
        if path.contains(".app/") || path.contains(".framework/") { return true }
        guard count >= 4 else { return false }
        let magic = base.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return [0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE, 0xCAFEBABE].contains(magic)
    }

    /// Writes the changed bytes back into the file, in place, and starts a new
    /// editing session on the saved content.
    ///
    /// - Parameter keepBackup: Copies the unchanged file to ``backupURL(for:)`` first —
    ///   next to ``resolvedURL``, the real file, when the file was opened through a link.
    /// - Returns: The backup copy, if one was made.
    /// - Throws: ``SaveError/changedOnDisk`` if another program changed the file since
    ///   it was opened, ``SaveError/notWritable`` without write permission, or the
    ///   file system error before writing. Once a write begins, the interruption names
    ///   the optional backup and whether the original editing session is safe to resume.
    @discardableResult
    func save(keepBackup: Bool) throws -> URL? {
        if let interruptedWrite, interruptedWrite.requiresReopen { throw interruptedWrite }
        guard isModified else { return nil }
        guard let expected = stamp, let named = Self.stamp(of: resolvedURL), expected.sameFileAndSize(as: named) else {
            throw SaveError.changedOnDisk
        }
        guard FileManager.default.isWritableFile(atPath: resolvedURL.path) else { throw SaveError.notWritable }
        guard named == expected else { throw SaveError.changedOnDisk }
        let runs = Self.runs(of: edits)
        guard runs.allSatisfy({ $0.offset >= 0 && $0.offset <= count - $0.bytes.count }) else { throw SaveError.changedOnDisk }
        // Validation after an error must not consult the original, possibly live mapping.
        let touched = Set(edits.keys).union(undoSteps.map(\.offset))
        let originals = Dictionary(uniqueKeysWithValues: touched.map { ($0, base[base.startIndex + $0]) })
        let backup = keepBackup ? try copyOriginalForRecovery() : nil
        let handle: FileHandle
        do {
            handle = try openForUpdate(resolvedURL)
        } catch {
            // Nothing was written to the target file yet; remove the unused backup.
            if let backup { try? FileManager.default.removeItem(at: backup) }
            throw error
        }
        var handleClosed = false
        defer { if !handleClosed { try? handle.close() } }
        var writeAttempted = false
        do {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, FileStamp(info) == expected,
                  Self.stamp(of: resolvedURL) == expected else { throw SaveError.changedOnDisk }
            for run in runs {
                try handle.seek(toOffset: UInt64(run.offset))
                writeAttempted = true   // a throwing write may already have changed a prefix
                try writeRun(handle, Data(run.bytes))
            }
            try handle.synchronize()
            try handle.close()
            handleClosed = true
            guard let (fresh, now) = readVerified(expected: expected, accepts: { bytes in
                edits.allSatisfy { bytes[bytes.startIndex + $0.key] == $0.value }
            }) else { throw SaveError.changedOnDisk }
            base = fresh
            stamp = now
        } catch {
            if !handleClosed {
                try? handle.close()
                handleClosed = true
            }
            if writeAttempted { throw recover(after: error, backup: backup, expected: expected, originals: originals) }
            if let backup { try? FileManager.default.removeItem(at: backup) }
            throw error
        }
        edits = [:]
        undoSteps = []
        pendingLowNibble = false
        interruptedWrite = nil
        return backup
    }

    /// Copy the resolved regular file. Backing up the link itself would retain no original bytes.
    private func copyOriginalForRecovery() throws -> URL {
        let target = Self.backupURL(for: resolvedURL)
        try FileManager.default.copyItem(at: resolvedURL, to: target)
        return target
    }

    /// Rebase onto the same file only if all touched bytes are still original or intended.
    /// Keep edits pending even if a read sees them: a failed write/flush is not a confirmed save.
    private func recover(after error: Error, backup: URL?, expected: FileStamp, originals: [Int: UInt8]) -> InterruptedWrite {
        var mustReopen = true
        if let (fresh, current) = readVerified(expected: expected, accepts: { bytes in
            originals.allSatisfy { offset, old in
                let value = bytes[bytes.startIndex + offset]
                return value == old || value == edits[offset]
            }
        }) {
            base = fresh
            stamp = current
            mustReopen = false
        } else {
            // The path may now name a different or shorter file. Old offsets must never be used on it.
            base = Data()
            discardChanges()
            cursor = 0
            stamp = nil
        }
        pendingLowNibble = false
        let failure = InterruptedWrite(backup: backup, requiresReopen: mustReopen, detail: error.localizedDescription)
        interruptedWrite = failure
        return failure
    }

    /// Never establish a new editing session on a replacement path or on a moving snapshot.
    private func readVerified(expected: FileStamp, accepts: (Data) -> Bool) -> (Data, FileStamp)? {
        guard let now = Self.stamp(of: resolvedURL), expected.sameFileAndSize(as: now),
              let fresh = try? Data(contentsOf: resolvedURL, options: .mappedIfSafe),
              fresh.count == expected.size, accepts(fresh), Self.stamp(of: resolvedURL) == now else { return nil }
        return (fresh, now)
    }

    /// Discards all unsaved changes.
    func discardChanges() {
        edits = [:]
        undoSteps = []
        pendingLowNibble = false
    }

    /// The changed bytes as contiguous runs, sorted by offset — one write per run.
    nonisolated static func runs(of edits: [Int: UInt8]) -> [(offset: Int, bytes: [UInt8])] {
        var result: [(offset: Int, bytes: [UInt8])] = []
        for offset in edits.keys.sorted() {
            guard let value = edits[offset] else { continue }
            if let last = result.last, last.offset + last.bytes.count == offset {
                result[result.count - 1].bytes.append(value)
            } else {
                result.append((offset, [value]))
            }
        }
        return result
    }

    /// A free backup name next to the file: `name.bak`, else `name.1.bak`, `name.2.bak` …
    nonisolated static func backupURL(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        var candidate = folder.appendingPathComponent(name + ".bak")
        var index = 1
        // lstat (`attributesOfItem`), not `fileExists`: `fileExists` follows links
        // and reports a dangling link as free. The copy would then fail ("file exists").
        while (try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil {
            candidate = folder.appendingPathComponent("\(name).\(index).bak")
            index += 1
        }
        return candidate
    }

    /// Returns how the save note names `backup`.
    ///
    /// It uses the name when the backup lies in the folder `url` was opened from, else the full path.
    /// Through a link, the backup lies next to the link's target.
    nonisolated static func backupDisplayName(_ backup: URL, openedFrom url: URL) -> String {
        let openedFolder = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let backupFolder = backup.deletingLastPathComponent().resolvingSymlinksInPath().path
        return openedFolder == backupFolder ? backup.lastPathComponent : backup.path
    }

    /// Returns the size and modification date of `url`; a final symlink is not followed.
    nonisolated static func stamp(of url: URL) -> FileStamp? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? FileStamp(info) : nil
    }
}

/// Character positions of the hex dump lines, for mapping a click to a byte.
///
/// Line layout: `OOOOOOOO  hh hh hh hh hh hh hh hh  hh hh … hh |aaaaaaaaaaaaaaaa|`
/// — at least 8 offset digits, two spaces, 16 bytes (one space apart, one extra after the
/// eighth), `|`, 16 characters, `|`.
enum HexLayout {
    static let bytesPerRow = 16
    static func offsetPrefix(_ rowOffset: Int) -> String { String(format: "%08llX  ", Int64(rowOffset)) }

    /// The byte (0–15) and column at character column `column`, `nil` outside both.
    ///
    /// A click on the space after a byte's two digits still hits that byte.
    static func hit(column: Int, rowOffset: Int = 0) -> (index: Int, column: HexEditBuffer.Column)? {
        let firstHexColumn = offsetPrefix(rowOffset).utf8.count
        let firstASCIIColumn = firstHexColumn + bytesPerRow * 3 + 2
        if column >= firstASCIIColumn && column < firstASCIIColumn + bytesPerRow {
            return (column - firstASCIIColumn, .ascii)
        }
        for index in 0..<bytesPerRow {
            let start = firstHexColumn + index * 3 + (index >= 8 ? 1 : 0)
            if (start...start + 2).contains(column) { return (index, .hex) }
        }
        return nil
    }
}
