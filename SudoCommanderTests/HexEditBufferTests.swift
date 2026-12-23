import XCTest
import Darwin
import SwiftUI
@testable import SudoCommander

/// Hex editor (⇧F3, edit mode): typing, cursor, undo, saving in place.
@MainActor
final class HexEditBufferTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("HexEdit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func file(_ bytes: [UInt8], name: String = "data.bin") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func test_SearchStopsAtHitLimitWithoutCopyingLargeMappingForOnePendingEdit() async throws {
        let size = 64 * 1024 * 1024, url = try file([])
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        let mapped = try Data(contentsOf: url, options: .alwaysMapped)
        func heapBytes() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return Int(stats.size_in_use)
        }
        let heapBefore = heapBytes()
        let input = HexSearch.Source(base: mapped, edits: [size - 1: 1])
        let heldBytes = heapBytes() - heapBefore
        XCTContext.runActivity(named: "Heap bytes while prepared inspector input is live: \(heldBytes)") { _ in
            mapped.withUnsafeBytes { (original: UnsafeRawBufferPointer) in
                input.base.withUnsafeBytes { (scan: UnsafeRawBufferPointer) in
                    XCTAssertTrue(original.baseAddress == scan.baseAddress, "keep the original mapping as the scan backing")
                }
            }
            XCTAssertLessThan(heldBytes, size / 2, "sparse search input must not retain a file-sized heap allocation")
        }
        _ = await FileInspectorView.searchMatches(in: Data(repeating: 0, count: 12_000), edits: [11_999: 1],
                                                  query: "0x00", handedOver: nil)
        var before = rusage(), after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
        let hits = await FileInspectorView.searchMatches(in: mapped, edits: [size - 1: 1],
                                                         query: "0x00", handedOver: nil)
        XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
        XCTAssertEqual(hits.count, 10_000)
        XCTAssertEqual(hits.last?.offset, 9_999)
        let growth = after.ru_maxrss - before.ru_maxrss // Darwin reports bytes; this is a process high-water difference.
        XCTContext.runActivity(named: "64 MiB sparse fixture: peak RSS increased by \(growth) bytes") { _ in
            XCTAssertLessThan(growth, size / 2, "an edit outside the first 10,000 hits must not materialize the full mapping")
        }
    }

    func test_SearchMatchesPendingBytesAcrossPageBoundariesWithoutChangingOriginalMapping() async {
        let boundaries = [4_096, 65_536, 1_048_576]
        var base = Data(repeating: 0x85, count: 1_048_576 + 5)
        var edits: [Int: UInt8] = [:]
        for boundary in boundaries {
            base[boundary - 2] = 0x11
            base[boundary - 1] = 0x22
            base[boundary + 1] = 0x44
            edits[boundary] = 0x33
        }
        let found = await FileInspectorView.searchMatches(in: base, edits: edits, query: "11 22 33 44", handedOver: nil)
        XCTAssertEqual(found.map(\.offset), boundaries.map { $0 - 2 })
        XCTAssertTrue(boundaries.allSatisfy { base[$0] == 0x85 })
        edits[boundaries[1] - 1] = 0xFF
        let fewer = await FileInspectorView.searchMatches(in: base, edits: edits, query: "11 22 33 44", handedOver: nil)
        XCTAssertEqual(fewer.map(\.offset), [boundaries[0] - 2, boundaries[2] - 2])
    }

    func test_TypeHexDigits_HighThenLowNibble_ThenNextByte() throws {
        let buffer = HexEditBuffer(url: try file([0x00, 0x11, 0x22]))
        XCTAssertTrue(buffer.typeHexDigit("a"))
        XCTAssertEqual(buffer.byte(at: 0), 0xA0, "first digit sets the high nibble")
        XCTAssertTrue(buffer.pendingLowNibble)
        XCTAssertEqual(buffer.cursor, 0)
        buffer.typeHexDigit("F")
        XCTAssertEqual(buffer.byte(at: 0), 0xAF)
        XCTAssertEqual(buffer.cursor, 1)
        XCTAssertFalse(buffer.typeHexDigit("g"), "no hex digit")
        XCTAssertEqual(buffer.edits, [0: 0xAF])
    }

    func test_TypeCharacter_OnlyPrintableASCII() throws {
        let buffer = HexEditBuffer(url: try file([0x00, 0x00]))
        buffer.setCursor(0, column: .ascii)
        XCTAssertTrue(buffer.typeCharacter("Z"))
        XCTAssertEqual(buffer.byte(at: 0), 0x5A)
        XCTAssertEqual(buffer.cursor, 1)
        XCTAssertFalse(buffer.typeCharacter("é"))
        XCTAssertFalse(buffer.typeCharacter("\n"))
        buffer.typeCharacter("!")
        XCTAssertEqual(buffer.cursor, 1, "cursor stays on the last byte")
    }

    func test_SettingOriginalValue_IsNoChange() throws {
        let buffer = HexEditBuffer(url: try file([0x41]))
        buffer.typeCharacter("B")
        XCTAssertTrue(buffer.isModified)
        buffer.setCursor(0)
        buffer.typeCharacter("A")
        XCTAssertFalse(buffer.isModified)
    }

    func test_CursorIsClamped_AndResetsNibble() throws {
        let buffer = HexEditBuffer(url: try file(Array(repeating: 0, count: 40)))
        buffer.moveCursor(by: -5)
        XCTAssertEqual(buffer.cursor, 0)
        buffer.moveCursor(by: 100)
        XCTAssertEqual(buffer.cursor, 39)
        buffer.typeHexDigit("1")
        buffer.moveCursor(by: -16)
        XCTAssertFalse(buffer.pendingLowNibble)
        XCTAssertEqual(buffer.cursor, 23)
    }

    func test_Undo_RevertsWholeByte_AndCursor() throws {
        let buffer = HexEditBuffer(url: try file([0x10, 0x20, 0x30]))
        buffer.setCursor(1)
        buffer.typeHexDigit("F")
        buffer.typeHexDigit("F")
        buffer.typeHexDigit("E")
        XCTAssertEqual(buffer.edits, [1: 0xFF, 2: 0xE0])
        buffer.undo()
        XCTAssertEqual(buffer.edits, [1: 0xFF])
        XCTAssertEqual(buffer.cursor, 2)
        buffer.undo()
        XCTAssertFalse(buffer.isModified, "both nibbles of a byte are one undo step")
        XCTAssertEqual(buffer.cursor, 1)
        XCTAssertFalse(buffer.canUndo)
    }

    func test_Save_WritesOnlyChangedBytes_InPlace_WithBackup() throws {
        let original: [UInt8] = Array(0..<64)
        let url = try file(original)
        let buffer = HexEditBuffer(url: url)
        buffer.setCursor(4)
        buffer.typeHexDigit("A"); buffer.typeHexDigit("B"); buffer.typeHexDigit("C"); buffer.typeHexDigit("D")
        buffer.setCursor(60, column: .ascii)
        buffer.typeCharacter("x")
        let backup = try XCTUnwrap(buffer.save(keepBackup: true))

        var expected = original
        expected[4] = 0xAB; expected[5] = 0xCD; expected[60] = 0x78
        XCTAssertEqual([UInt8](try Data(contentsOf: url)), expected)
        XCTAssertEqual([UInt8](try Data(contentsOf: backup)), original)
        XCTAssertEqual(backup.lastPathComponent, "data.bin.bak")
        XCTAssertFalse(buffer.isModified)
        XCTAssertEqual(buffer.byte(at: 4), 0xAB, "buffer now shows the saved content")
        XCTAssertEqual(HexEditBuffer.backupURL(for: url).lastPathComponent, "data.bin.1.bak", "no overwrite of a backup")
    }

    func test_Save_WithoutBackup_AndNothingToSave() throws {
        let url = try file([1, 2, 3])
        let buffer = HexEditBuffer(url: url)
        XCTAssertNil(try buffer.save(keepBackup: true), "no changes → nothing written")
        buffer.typeCharacter("A")
        XCTAssertNil(try buffer.save(keepBackup: false))
        XCTAssertEqual([UInt8](try Data(contentsOf: url)), [0x41, 2, 3])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["data.bin"])
    }

    func test_InterruptedWrite_OpenFailsBeforeAnyWrite_LeavesUndoAndRemovesUnusedBackup() throws {
        let url = try file([1, 2, 3])
        let buffer = HexEditBuffer(url: url, openForUpdate: { _ in throw CocoaError(.fileWriteNoPermission) })
        buffer.typeCharacter("A")
        XCTAssertThrowsError(try buffer.save(keepBackup: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["data.bin"])
        buffer.undo()
        XCTAssertFalse(buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
    }

    func test_InterruptedWrite_FirstRunCanChangeBytesThenThrow_BackupAndOriginalUndoSurvive() throws {
        let url = try file([1, 2, 3])
        var fail = true
        let buffer = HexEditBuffer(url: url, writeRun: { handle, data in
            if fail { fail = false; try handle.write(contentsOf: data.prefix(1)); throw CocoaError(.fileWriteOutOfSpace) }
            try handle.write(contentsOf: data)
        })
        buffer.typeCharacter("A"); buffer.typeCharacter("B")
        XCTAssertThrowsError(try buffer.save(keepBackup: true)) { XCTAssertTrue($0.localizedDescription.contains("data.bin.bak")) }
        XCTAssertEqual(try Data(contentsOf: url), Data([65, 2, 3]), "a throwing write really changed the first byte")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("data.bin.bak")), Data([1, 2, 3]))
        buffer.undo(); buffer.undo()
        XCTAssertEqual(buffer.byte(at: 0), 1)
        XCTAssertTrue(buffer.isModified, "putting an already written byte back must stay a pending write")
        try buffer.save(keepBackup: false)
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
    }

    func test_InterruptedWrite_AfterCompleteRun_UndoRestoresDiskAndNoBackupIsInvented() throws {
        let url = try file([1, 2, 3, 4])
        var calls = 0
        let buffer = HexEditBuffer(url: url, writeRun: { handle, data in
            calls += 1
            if calls == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try handle.write(contentsOf: data)
        })
        buffer.typeCharacter("A"); buffer.setCursor(3); buffer.typeCharacter("D")
        XCTAssertThrowsError(try buffer.save(keepBackup: false))
        XCTAssertEqual(try Data(contentsOf: url), Data([65, 2, 3, 4]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["data.bin"])
        buffer.undo(); buffer.undo()
        XCTAssertTrue(buffer.isModified)
        XCTAssertEqual(buffer.byte(at: 0), 1)
        try buffer.save(keepBackup: false)
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3, 4]))
    }

    func test_InterruptedWrite_FileReplacedBeforeRecovery_DoesNotEditOrUndoOnDifferentFile() throws {
        let url = try file([1, 2, 3])
        let buffer = HexEditBuffer(url: url, writeRun: { handle, data in
            try handle.write(contentsOf: data)
            try Data([7, 7, 7]).write(to: url, options: .atomic)
            throw CocoaError(.fileWriteUnknown)
        })
        buffer.typeCharacter("A")
        XCTAssertThrowsError(try buffer.save(keepBackup: true))
        XCTAssertFalse(buffer.canUndo)
        XCTAssertFalse(buffer.typeCharacter("B"))
        XCTAssertThrowsError(try buffer.save(keepBackup: false))
        XCTAssertEqual(try Data(contentsOf: url), Data([7, 7, 7]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("data.bin.bak")), Data([1, 2, 3]))
    }

    func test_InterruptedWrite_RetryReappliesOnlyTheDraftAndLeavesOriginalBackupIntact() throws {
        let url = try file([1, 2, 3, 4])
        var fail = true
        let buffer = HexEditBuffer(url: url, writeRun: { handle, data in
            try handle.write(contentsOf: data)
            if fail { fail = false; throw CocoaError(.fileWriteOutOfSpace) }
        })
        buffer.typeCharacter("A"); buffer.setCursor(3); buffer.typeCharacter("D")
        XCTAssertThrowsError(try buffer.save(keepBackup: true))
        XCTAssertTrue(buffer.isModified, "a read-back cannot confirm the failed save")
        XCTAssertEqual(buffer.interruptedWrite?.requiresReopen, false)
        try buffer.save(keepBackup: false)
        XCTAssertNil(buffer.interruptedWrite)
        XCTAssertEqual(try Data(contentsOf: url), Data([65, 2, 3, 68]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("data.bin.bak")), Data([1, 2, 3, 4]))
    }

    func test_InterruptedWrite_TruncatedFileOrUnexpectedThirdByteCannotBeRebased() throws {
        for truncate in [true, false] {
            let url = try file([1, 2, 3], name: truncate ? "short" : "changed")
            let buffer = HexEditBuffer(url: url, writeRun: { handle, data in
                try handle.write(contentsOf: data)
                if truncate {
                    try handle.truncate(atOffset: 1)
                } else {
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: Data([99]))
                }
                throw CocoaError(.fileWriteUnknown)
            })
            buffer.typeCharacter("A")
            XCTAssertThrowsError(try buffer.save(keepBackup: true))
            XCTAssertEqual(buffer.interruptedWrite?.requiresReopen, true)
            XCTAssertFalse(buffer.canUndo)
            XCTAssertFalse(buffer.typeHexDigit("2"))
            XCTAssertThrowsError(try buffer.save(keepBackup: false))
            XCTAssertEqual(try Data(contentsOf: url), truncate ? Data([65]) : Data([99, 2, 3]))
        }
    }

    func test_Save_ReplacementBetweenBackupAndOpen_EvenWithSameSizeAndDate_IsNeverWritten() throws {
        let url = try file([1, 2, 3])
        let other = try file([7, 7, 7], name: "replacement")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for path in [url, other] { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path) }
        let buffer = HexEditBuffer(url: url, openForUpdate: { path in
            try FileManager.default.removeItem(at: path)
            try FileManager.default.moveItem(at: other, to: path)
            return try FileHandle(forUpdating: path)
        })
        buffer.typeCharacter("A")
        XCTAssertThrowsError(try buffer.save(keepBackup: true)) { XCTAssertEqual($0 as? HexEditBuffer.SaveError, .changedOnDisk) }
        XCTAssertEqual(try Data(contentsOf: url), Data([7, 7, 7]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("data.bin.bak").path))
    }

    func test_Save_RefusesWhenFileChangedOnDisk() throws {
        let url = try file([1, 2, 3])
        let buffer = HexEditBuffer(url: url)
        buffer.typeCharacter("A")
        try Data([9, 9, 9, 9]).write(to: url)
        XCTAssertThrowsError(try buffer.save(keepBackup: false)) { error in
            XCTAssertEqual(error as? HexEditBuffer.SaveError, .changedOnDisk)
        }
        XCTAssertEqual([UInt8](try Data(contentsOf: url)), [9, 9, 9, 9], "the other program's content stays")
    }

    func test_Save_RefusesAnInPlaceExternalChangeEvenIfModificationDateWasRestored() throws {
        let url = try file([1, 2, 3])
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let buffer = HexEditBuffer(url: url)
        buffer.typeCharacter("A")
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: Data([9, 2, 3]))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        XCTAssertThrowsError(try buffer.save(keepBackup: true)) { XCTAssertEqual($0 as? HexEditBuffer.SaveError, .changedOnDisk) }
        XCTAssertEqual(try Data(contentsOf: url), Data([9, 2, 3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["data.bin"])
    }

    func test_Save_RefusesWithoutWritePermission() throws {
        let url = try file([1, 2, 3])
        let buffer = HexEditBuffer(url: url)
        buffer.typeCharacter("A")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        XCTAssertThrowsError(try buffer.save(keepBackup: false)) { error in
            XCTAssertEqual(error as? HexEditBuffer.SaveError, .notWritable)
        }
    }

    // MARK: - Symbolic links (⇧F3 passes the link's own URL)

    /// The real file in `real/`, a symbolic link to it in `links/`.
    private func linkedFile(_ bytes: [UInt8]) throws -> (link: URL, target: URL) {
        let manager = FileManager.default
        let realFolder = root.appendingPathComponent("real")
        let linkFolder = root.appendingPathComponent("links")
        try manager.createDirectory(at: realFolder, withIntermediateDirectories: true)
        try manager.createDirectory(at: linkFolder, withIntermediateDirectories: true)
        let target = realFolder.appendingPathComponent("data.bin")
        try Data(bytes).write(to: target)
        let link = linkFolder.appendingPathComponent("link.bin")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        return (link, target)
    }

    /// The backup copied the LINK: `link.bin.bak` pointed at the target that was
    /// changed right after, so the way back after saving (ADR 0017) was gone.
    func test_Save_ThroughSymlink_BackupIsARegularCopyOfTheOriginal() throws {
        let (link, target) = try linkedFile([1, 2, 3, 4])
        let buffer = HexEditBuffer(url: link)
        buffer.typeCharacter("A")
        let backup = try XCTUnwrap(buffer.save(keepBackup: true))

        let type = try FileManager.default.attributesOfItem(atPath: backup.path)[.type] as? FileAttributeType
        XCTAssertEqual(type, .typeRegular, "the backup is a copy, not a link")
        XCTAssertEqual([UInt8](try Data(contentsOf: backup)), [1, 2, 3, 4], "the backup keeps the original bytes")
        XCTAssertEqual([UInt8](try Data(contentsOf: target)), [0x41, 2, 3, 4], "the target has the edit")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path,
                       "the link stays a link")
        XCTAssertEqual(backup.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       target.deletingLastPathComponent().resolvingSymlinksInPath().path, "next to the real file")
        XCTAssertEqual(backup.lastPathComponent, "data.bin.bak")
    }

    /// The stamp was the link's own (lstat): another program's change of the
    /// target went unnoticed, and saving overwrote it.
    func test_Save_ThroughSymlink_RefusesWhenTargetChangedOnDisk() throws {
        let (link, target) = try linkedFile([1, 2, 3])
        let buffer = HexEditBuffer(url: link)
        buffer.typeCharacter("A")
        try Data([9, 9, 9, 9, 9]).write(to: target)
        XCTAssertThrowsError(try buffer.save(keepBackup: false)) { error in
            XCTAssertEqual(error as? HexEditBuffer.SaveError, .changedOnDisk)
        }
        XCTAssertEqual([UInt8](try Data(contentsOf: target)), [9, 9, 9, 9, 9], "the other program's content stays")
    }

    /// `fileExists` follows links: a dangling `data.bin.bak` link counted as a
    /// free name, and the backup copy then failed ("file exists").
    func test_BackupURL_DanglingLinkWithTheBackupName_TakesTheNextName() throws {
        let url = try file([1, 2, 3])
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("data.bin.bak").path,
                                                   withDestinationPath: "gone.bin")
        XCTAssertEqual(HexEditBuffer.backupURL(for: url).lastPathComponent, "data.bin.1.bak")
        let buffer = HexEditBuffer(url: url)
        buffer.typeCharacter("A")
        XCTAssertEqual(try buffer.save(keepBackup: true)?.lastPathComponent, "data.bin.1.bak")
    }

    /// Through a link the backup lies next to the target, not in the panel's
    /// folder: the note after saving names its full path then.
    func test_BackupDisplayName_OutsideTheOpenedFolder_IsTheFullPath() throws {
        let (link, target) = try linkedFile([1])
        let backup = HexEditBuffer.backupURL(for: target.resolvingSymlinksInPath())
        XCTAssertEqual(HexEditBuffer.backupDisplayName(backup, openedFrom: target), "data.bin.bak")
        XCTAssertEqual(HexEditBuffer.backupDisplayName(backup, openedFrom: link), backup.path)
    }

    /// A dangling link resolves to itself: no bytes, nothing to edit or save.
    func test_DanglingSymlink_OpensEmpty_NothingToEdit() throws {
        let link = root.appendingPathComponent("dangling.bin")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "gone.bin")
        let buffer = HexEditBuffer(url: link)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertFalse(buffer.typeHexDigit("4"))
        XCTAssertFalse(buffer.typeCharacter("A"))
        XCTAssertNil(try buffer.save(keepBackup: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["dangling.bin"])
    }

    // MARK: - Undo of bytes typed with their own value

    /// Typing the value a byte already has recorded an undo step that changed
    /// nothing: a later ⌘Z seemed to do nothing.
    func test_TypeHexDigits_SameValue_RecordsNoUndoStep() throws {
        let buffer = HexEditBuffer(url: try file([0x41, 0x00]))
        buffer.typeHexDigit("4")
        buffer.typeHexDigit("1")
        XCTAssertEqual(buffer.byte(at: 0), 0x41)
        XCTAssertFalse(buffer.isModified)
        XCTAssertFalse(buffer.canUndo, "no step for a byte that kept its value")
        XCTAssertEqual(buffer.cursor, 1)
    }

    /// The high nibble alone keeps the value (4 of 0x41); the step must stay,
    /// or 41 → 42 could not be undone.
    func test_TypeHexDigits_OnlyLowNibbleChanges_IsUndoable() throws {
        let buffer = HexEditBuffer(url: try file([0x41]))
        buffer.typeHexDigit("4")
        buffer.typeHexDigit("2")
        XCTAssertEqual(buffer.byte(at: 0), 0x42)
        buffer.undo()
        XCTAssertEqual(buffer.byte(at: 0), 0x41)
        XCTAssertFalse(buffer.isModified)
        XCTAssertFalse(buffer.canUndo)
    }

    func test_TypeCharacter_SameValue_RecordsNoUndoStep() throws {
        let buffer = HexEditBuffer(url: try file([0x41, 0x00]))
        buffer.setCursor(0, column: .ascii)
        buffer.typeCharacter("A")
        XCTAssertFalse(buffer.canUndo)
        XCTAssertEqual(buffer.cursor, 1, "the cursor still moves on")
    }

    /// 41 → FF → 41: nothing is changed any more, but the history is still there
    /// (the view shows ⌘Z by `canUndo`, not by `isModified`).
    func test_Undo_AfterTypingTheOriginalBack_RestoresTheIntermediateValue() throws {
        let buffer = HexEditBuffer(url: try file([0x41]))
        for digit in "FF41" { buffer.typeHexDigit(digit) }
        XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(buffer.canUndo)
        buffer.undo()
        XCTAssertEqual(buffer.byte(at: 0), 0xFF)
        buffer.undo()
        XCTAssertEqual(buffer.byte(at: 0), 0x41)
        XCTAssertFalse(buffer.canUndo)
    }

    func test_Runs_GroupContiguousBytes() {
        let runs = HexEditBuffer.runs(of: [7: 1, 3: 9, 4: 8, 5: 7, 20: 0])
        XCTAssertEqual(runs.map(\.offset), [3, 7, 20])
        XCTAssertEqual(runs.map(\.bytes), [[9, 8, 7], [1], [0]])
    }

    func test_Apply_EditsForSearch() {
        let data = Data([0, 0, 0])
        XCTAssertEqual(HexSearch.Source(base: data, edits: [1: 0x41]).matches(query: "0x41", interpretation: .auto),
                       [.init(offset: 1, length: 1)])
        XCTAssertTrue(HexSearch.Source(base: data, edits: [:]).matches(query: "0x41", interpretation: .auto).isEmpty)
    }

    func test_LooksLikeProgram() throws {
        XCTAssertTrue(HexEditBuffer(url: try file([0xCF, 0xFA, 0xED, 0xFE, 0x07], name: "tool")).looksLikeProgram)
        XCTAssertTrue(HexEditBuffer(url: try file([0xCA, 0xFE, 0xBA, 0xBE], name: "fat")).looksLikeProgram)
        XCTAssertFalse(HexEditBuffer(url: try file([0x25, 0x50, 0x44, 0x46], name: "doc.pdf")).looksLikeProgram)
    }

    func test_Layout_HitTesting() {
        XCTAssertNil(HexLayout.hit(column: 3), "offset column")
        XCTAssertEqual(HexLayout.hit(column: 10)?.index, 0)
        XCTAssertEqual(HexLayout.hit(column: 11)?.index, 0)
        XCTAssertEqual(HexLayout.hit(column: 13)?.index, 1)
        XCTAssertEqual(HexLayout.hit(column: 35)?.index, 8, "after the extra gap")
        XCTAssertEqual(HexLayout.hit(column: 57)?.index, 15)
        XCTAssertEqual(HexLayout.hit(column: 57)?.column, .hex)
        XCTAssertNil(HexLayout.hit(column: 59), "the | separator")
        XCTAssertEqual(HexLayout.hit(column: 60)?.index, 0)
        XCTAssertEqual(HexLayout.hit(column: 60)?.column, .ascii)
        XCTAssertEqual(HexLayout.hit(column: 75)?.index, 15)
        XCTAssertNil(HexLayout.hit(column: 76))
    }

    func test_Layout_ClickMatchesPrintedByteAcrossFourGiBBoundary() {
        for offset in [0xFFFF_FFF0, 0x1_0000_0000] {
            let prefix = HexLayout.offsetPrefix(offset)
            let row = prefix + "00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F |abcdefghijklmnop|"
            for (needle, index, kind) in [("00 ", 0, HexEditBuffer.Column.hex), ("0F ", 15, .hex),
                                          ("a", 0, .ascii), ("p", 15, .ascii)] {
                let column = (row as NSString).range(of: needle, options: [], range: NSRange(prefix.utf16.count..<row.utf16.count)).location
                let hit = HexLayout.hit(column: column, rowOffset: offset)
                XCTAssertEqual(hit?.index, index)
                XCTAssertEqual(hit?.column, kind)
            }
            XCTAssertNil(HexLayout.hit(column: prefix.count - 1, rowOffset: offset))
            XCTAssertNil(HexLayout.hit(column: (row as NSString).range(of: "|").location, rowOffset: offset))
        }
    }

    func test_TabAfterHighNibble_StartsFreshByteAndDropsNoOpUndo() throws {
        let buffer = HexEditBuffer(url: try file([0x41, 0x22]))
        buffer.typeHexDigit("4")
        buffer.toggleColumn(); buffer.toggleColumn()
        XCTAssertFalse(buffer.pendingLowNibble)
        XCTAssertFalse(buffer.canUndo)
        buffer.typeHexDigit("F")
        XCTAssertEqual(buffer.cursor, 0)
        XCTAssertEqual(buffer.byte(at: 0), 0xF1)
        buffer.toggleColumn()
        XCTAssertFalse(buffer.pendingLowNibble)
        XCTAssertTrue(buffer.canUndo, "an actual high-nibble change must survive the column switch")
        buffer.undo()
        XCTAssertEqual(buffer.byte(at: 0), 0x41)
    }

    func test_TypeHexHighNibble_SameValueThenMoveCursor_DropsNoOpUndoStep() throws {
        let buffer = HexEditBuffer(url: try file([0x41, 0x00]))
        buffer.typeHexDigit("4")
        XCTAssertTrue(buffer.pendingLowNibble)
        buffer.moveCursor(by: 1)
        XCTAssertFalse(buffer.pendingLowNibble)
        XCTAssertFalse(buffer.isModified)
        XCTAssertFalse(buffer.canUndo, "abandoning an unchanged high nibble must not leave a no-op undo step")
    }

    func test_HexEditBuffer_FIFO_OpensEmptyWithoutHanging() {
        let fifo = root.appendingPathComponent("pipe.fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let buffer = HexEditBuffer(url: fifo)
        XCTAssertEqual(buffer.count, 0)
    }

    func test_FileInspectorView_DecodePreviewText_TrimsSplitUTF8AtBoundary() {
        // "A€" = 0x41, 0xE2, 0x82, 0xAC; split mid-character after 0xE2 0x82.
        let truncatedBytes = Data([0x41, 0xC3, 0xBC, 0xE2, 0x82]) // "Aü" + incomplete "€"
        XCTAssertEqual(FileInspectorView.decodePreviewText(truncatedBytes, truncated: true), "Aü",
                       "truncated UTF-8 slice must trim the split trailing bytes instead of falling back to Latin-1")
    }
}

#if DEBUG
// Exercise the hosted AppKit viewport with real cursor and search updates.
extension HexEditBufferTests {
    func test_InspectorInvalidatesSearchResultsWhenAnEditReplacesAMatch() async throws {
        let suite = "InspectorSearch-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = PanelTabsPersistence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: store)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: store)
        let app = AppViewModel(testingLeft: left, right: right)
        let buffer = HexEditBuffer(url: try file(Array(UInt8.min...UInt8.max)))
        let view = FileInspectorView(testingBuffer: buffer, mode: .hex, findText: "ABC")
            .environmentObject(app).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        func hasTwoMatches(_ item: AnyObject, depth: Int = 0) -> Bool {
            guard depth < 10 else { return false }
            if item.accessibilityRole?() == .staticText, let text: String = item.accessibilityValue?(),
               text.contains("1 of 2") || text.contains("1 von 2") { return true }
            return (item.accessibilityChildren?() ?? []).contains { hasTwoMatches($0 as AnyObject, depth: depth + 1) }
        }
        for _ in 0..<10 where !hasTwoMatches(host) { try await settle(host) }
        XCTAssertTrue(hasTwoMatches(host))
        buffer.setCursor(0x41)
        try await settle(host)
        XCTAssertTrue(hasTwoMatches(host), "Moving the cursor alone keeps the matches")
        buffer.typeCharacter("F")
        buffer.typeCharacter("x")
        try await settle(host)
        XCTAssertFalse(hasTwoMatches(host), "FxC must no longer appear as an ABC match")
        let found = await FileInspectorView.searchMatches(in: buffer.base, edits: buffer.edits,
                                                          query: "ABC", handedOver: "ABC")
        XCTAssertEqual(found, [HexSearch.Match(offset: 0x61, length: 3)])
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScrollView(in: child) { return scroll }
        }
        return nil
    }

    func test_HexViewport_RevealsRepeatedEndAndEditsAfterManualScroll() async throws {
        let buffer = HexEditBuffer(url: try file(Array(repeating: 0, count: 16_384)))
        let view = HexDumpView(buffer: buffer, highlight: nil, editing: true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        try await settle(host)
        let scroll = try XCTUnwrap(findScrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        buffer.setCursor(buffer.count - 1)
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        func scrollAway() {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        }
        scrollAway()
        buffer.setCursor(buffer.count - 1)
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1, "Repeated End")
        scrollAway()
        buffer.typeHexDigit("6")
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1, "High nibble")
        scrollAway()
        buffer.typeHexDigit("7")
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1, "Low nibble at EOF")
        scrollAway()
        buffer.undo()
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1, "Undo at EOF")
    }

    func test_HexViewport_EnteringEditUsesMatchButRemountingKeepsMovedCursorVisible() async throws {
        let buffer = HexEditBuffer(url: try file(Array(repeating: 0, count: 16_384)))
        let match = HexSearch.Match(offset: buffer.count - 3, length: 2)
        var view = HexDumpView(buffer: buffer, highlight: match, editing: false)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        try await settle(host)
        let scroll = try XCTUnwrap(findScrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        view.editing = true
        host.rootView = view
        try await settle(host)
        XCTAssertEqual(buffer.cursor, match.offset, "Edit the match just shown to the reader")
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        buffer.setCursor(0)
        try await settle(host)
        let remounted = NSHostingView(rootView: view)
        window.contentView = remounted
        try await settle(remounted)
        XCTAssertEqual(buffer.cursor, 0)
        let restored = try XCTUnwrap(findScrollView(in: remounted))
        XCTAssertEqual(restored.documentVisibleRect.minY, 0, accuracy: 1, "Text → Hex must show the actual insertion point")
    }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func test_JumpToLastByte_DoesNotFormatInterveningRows() async throws {
        let lastRow = 8_192
        let url = try file(Array(repeating: 0, count: (lastRow + 1) * HexLayout.bytesPerRow))
        let buffer = HexEditBuffer(url: url)
        var formatted = [Int]()
        var view = HexDumpView(buffer: buffer, highlight: nil, editing: true)
        view.didFormatRow = { formatted.append($0) }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        try await settle(host)
        XCTAssertTrue(formatted.contains(0))
        formatted.removeAll()
        buffer.setCursor(buffer.count - 1)
        try await settle(host)
        XCTAssertTrue(formatted.contains(lastRow), "The last row must be visible after End.")
        XCTAssertLessThan(formatted.count, 256, "Jumping to End must not generate the intervening hex dump.")
    }

    func test_HexViewport_ScrollsBetweenStartAndLargeSearchHit() async throws {
        let boundary = Int(UInt32.max) + 1
        let url = try file([])
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(boundary + 16))
        try handle.close()
        let buffer = HexEditBuffer(url: url)
        XCTAssertEqual(buffer.count, boundary + 16)
        var formatted = [Int]()
        var view = HexDumpView(buffer: buffer, highlight: nil)
        view.didFormatRow = { formatted.append($0) }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        try await settle(host)
        let scroll = try XCTUnwrap(findScrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(formatted.contains(0))
        formatted.removeAll()
        view.highlight = HexSearch.Match(offset: boundary - 2, length: 4)
        host.rootView = view
        try await settle(host)
        XCTAssertTrue(formatted.contains(boundary / 16 - 1))
        XCTAssertTrue(formatted.contains(boundary / 16))
        XCTAssertLessThan(formatted.count, 256)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        formatted.removeAll()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 9_000))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)
        XCTAssertTrue(formatted.contains(500))
        XCTAssertLessThan(formatted.count, 256)
        formatted.removeAll()
        view.highlight = HexSearch.Match(offset: 0, length: 1)
        host.rootView = view
        try await settle(host)
        XCTAssertTrue(formatted.contains(0))
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        XCTAssertLessThan(formatted.count, 256)
    }
}
#endif
