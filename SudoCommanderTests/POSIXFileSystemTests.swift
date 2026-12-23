import XCTest
@testable import SudoCommander

/// Names keep their Unicode form on disk: a precomposed "Ä"
/// (NFC) copied, moved, renamed or created through the app must not arrive
/// as "A" + U+0308 (NFD), which is what `FileManager` writes. The checks read
/// the directory entries back with `readdir`, so they see the stored bytes.
/// The helper itself is covered as well: exclusive create and rename, the
/// wording of errno reasons, the fallback on volumes without `RENAME_EXCL`,
/// and the copy engine's error texts.
final class POSIXFileSystemTests: XCTestCase {
    private var root: URL!
    private var german: Bool { Bundle(for: AppViewModel.self).preferredLocalizations.first == "de" }
    private let nfc = "Umlaute_\u{00C4}\u{00D6}\u{00DC}\u{00DF}"          // precomposed
    private let nfd = "u\u{0308}_nfd"                                    // decomposed, stays decomposed

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("posix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dst"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var src: URL { root.appendingPathComponent("src") }
    private var dst: URL { root.appendingPathComponent("dst") }

    /// The entry names of `folder` exactly as stored, via `readdir`.
    private func storedNames(in folder: URL) -> [[UInt8]] {
        guard let dir = opendir(folder.path) else { return [] }
        defer { closedir(dir) }
        var names: [[UInt8]] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    Array(UnsafeBufferPointer(start: UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self),
                                              count: Int(entry.pointee.d_namlen)))
                }
            }
            if name != [46], name != [46, 46] { names.append(name) }   // "." and ".."
        }
        return names
    }

    private func assertStored(_ name: String, in folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        func scalars(_ string: String) -> [String] { string.unicodeScalars.map { String(format: "U+%04X", $0.value) } }
        let stored = storedNames(in: folder)
        let storedScalars = stored.map { scalars(String(decoding: $0, as: UTF8.self)) }
        XCTAssertTrue(stored.contains(Array(name.utf8)),
                      "expected the bytes of \(scalars(name)) in \(storedScalars)", file: file, line: line)
    }

    private func item(at url: URL) -> FileItem {
        FileItem(id: url.path, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                 kind: .regularFile, size: nil, modificationDate: nil, typeDescription: "",
                 isHidden: false, isDirectoryLike: false)
    }

    /// Creates `name` in `src` with the exact bytes of `name` (like `cp` or Terminal).
    private func makeSource(_ name: String, contents: String = "x") throws -> URL {
        try POSIXFileSystem.createFile(in: src, name: name, contents: Data(contents.utf8))
        assertStored(name, in: src)   // the fixture itself is byte-exact
        return src.appendingPathComponent(name)
    }

    // MARK: - The helper itself

    func test_LinkTargetBytes_PreservesShortAndLongDanglingTargets() throws {
        // Use symlink directly so both Unicode forms reach the filesystem unchanged.
        let longTarget = String(repeating: "\u{e9}/e\u{301}/", count: 72) + "missing"
        for target in [longTarget, "x"] {
            let link = src.appendingPathComponent("alias")
            XCTAssertEqual(symlink(target, link.path), 0)
            XCTAssertEqual(try POSIXFileSystem.linkTargetBytes(at: link), Data(target.utf8))
            try FileManager.default.removeItem(at: link)
        }
    }

    func test_LinkTargetBytes_ReportsMissingLinkAndRegularFile() throws {
        let file = try makeSource("regular")
        XCTAssertThrowsError(try POSIXFileSystem.linkTargetBytes(at: file)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EINVAL)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try POSIXFileSystem.linkTargetBytes(at: file)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOENT)
        }
    }

    func test_CreateFile_RefusesAnExistingFile() throws {
        let url = try makeSource("a.txt")
        XCTAssertThrowsError(try POSIXFileSystem.createFile(in: src, name: "a.txt"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "x", "the existing file is untouched")
    }

    /// Content is written into a hidden sibling and published with an exclusive
    /// rename. A failed write leaves nothing behind, and it never removes an
    /// entry that another program put under the name meanwhile.
    func test_CreateFile_FailedWrite_LeavesNothing_AndNeverRemovesAnotherProgramsFile() throws {
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dst.path).sorted() }
        let target = dst.appendingPathComponent("report.txt")

        XCTAssertThrowsError(try POSIXFileSystem.createFile(in: dst, name: "report.txt", contents: Data("abc".utf8),
                                                            write: { handle, data in
            try handle.write(contentsOf: data.prefix(1))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "nothing under the name while writing")
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        XCTAssertEqual(try names(), [], "neither the file nor its hidden sibling stays")

        // Another program saves a file under the same name while ours is written; then our write fails.
        XCTAssertThrowsError(try POSIXFileSystem.createFile(in: dst, name: "report.txt", contents: Data("abc".utf8),
                                                            write: { _, _ in
            try Data("the other program's file".utf8).write(to: target)
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        XCTAssertEqual(try names(), ["report.txt"])
        XCTAssertEqual(try Data(contentsOf: target), Data("the other program's file".utf8), "its file is untouched")

        // The same, with a write that succeeds: the publish must not replace the other file.
        XCTAssertThrowsError(try POSIXFileSystem.createFile(in: dst, name: "notes.txt", contents: Data("ours".utf8),
                                                            write: { handle, data in
            try handle.write(contentsOf: data)
            try Data("theirs".utf8).write(to: self.dst.appendingPathComponent("notes.txt"))
        })) { error in
            XCTAssertEqual((error as? POSIXFileSystemError)?.code, EEXIST)
        }
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("notes.txt")), Data("theirs".utf8))
        XCTAssertEqual(try names(), ["notes.txt", "report.txt"], "no hidden sibling stays")

        try POSIXFileSystem.createFile(in: dst, name: "whole.txt", contents: Data("abc".utf8))
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("whole.txt")), Data("abc".utf8))
        XCTAssertEqual(try names(), ["notes.txt", "report.txt", "whole.txt"])
    }

    func test_Rename_RefusesAnExistingDestination_UnlessReplacing() throws {
        let a = try makeSource("a.txt", contents: "A")
        let b = try makeSource("b.txt", contents: "B")
        XCTAssertThrowsError(try POSIXFileSystem.rename(a, toParent: src, name: "b.txt")) { error in
            XCTAssertTrue(error.localizedDescription.contains(self.german ? "existiert bereits" : "already exists"),
                          "the reason is worded for the user, not errno's text: \(error.localizedDescription)")
        }
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "B")
        try POSIXFileSystem.rename(a, toParent: src, name: "b.txt", replacing: true)
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "A")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    }

    func test_Reason_NamesCommonErrnoValues_AndFallsBackToTheSystemText() {
        XCTAssertEqual(POSIXFileSystem.reason(for: EEXIST),
                       german ? "ein Objekt mit diesem Namen existiert bereits" : "an item with that name already exists")
        XCTAssertEqual(POSIXFileSystem.reason(for: ENOSPC), german ? "das Volume ist voll" : "the volume is full")
        XCTAssertEqual(POSIXFileSystem.reason(for: EIO), String(cString: strerror(EIO)))
    }

    func test_CreateDirectory_And_Symlink_KeepNFC() throws {
        try POSIXFileSystem.createDirectory(in: src, name: nfc)
        try POSIXFileSystem.createSymbolicLink(in: src, name: "link_\(nfc)", destination: "target")
        assertStored(nfc, in: src)
        assertStored("link_\(nfc)", in: src)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: src.appendingPathComponent("link_\(nfc)").path), "target")
    }

    /// Foundation decomposes a name when it builds a URL. `storedName(of:)`
    /// reads the stored form back, and `name(_:like:)` gives another name the
    /// form of a reference name.
    func test_StoredName_And_FormTransfer() throws {
        _ = try makeSource("\(nfc).txt")
        let viaURL = src.appendingPathComponent("\(nfc).txt")
        XCTAssertNotEqual(Array(viaURL.lastPathComponent.unicodeScalars), Array("\(nfc).txt".unicodeScalars),
                          "the URL holds the decomposed form (that is the bug being worked around)")
        XCTAssertEqual(Array(POSIXFileSystem.storedName(of: viaURL).unicodeScalars), Array("\(nfc).txt".unicodeScalars))
        XCTAssertEqual(POSIXFileSystem.storedName(of: src.appendingPathComponent("missing")), "missing")

        let copyName = viaURL.deletingPathExtension().lastPathComponent + " copy.txt"   // decomposed
        XCTAssertEqual(Array(POSIXFileSystem.name(copyName, like: "\(nfc).txt").unicodeScalars),
                       Array("\(nfc) copy.txt".unicodeScalars), "a precomposed reference gives a precomposed name")
        XCTAssertEqual(Array(POSIXFileSystem.name("\(nfc) copy.txt", like: "\(nfd).txt").unicodeScalars),
                       Array("\(nfc) copy.txt".decomposedStringWithCanonicalMapping.unicodeScalars),
                       "a decomposed reference gives a decomposed name")
        XCTAssertEqual(POSIXFileSystem.name("plain 2.txt", like: "plain.txt"), "plain 2.txt")
    }

    // MARK: - Through the service

    /// A rename that changes only the Unicode form ("A" + U+0308 → "Ä") is not
    /// a no-op. The stored bytes change, via a temp sibling, as in a case-only
    /// rename.
    func test_Rename_ChangingOnlyTheUnicodeForm_RewritesTheStoredName() throws {
        let decomposed = "\(nfc).txt".decomposedStringWithCanonicalMapping
        try POSIXFileSystem.createFile(in: src, name: decomposed, contents: Data("x".utf8))
        assertStored(decomposed, in: src)
        try FileOperationService().rename(item: item(at: src.appendingPathComponent(decomposed)), to: "\(nfc).txt")
        assertStored("\(nfc).txt", in: src)
        XCTAssertEqual(storedNames(in: src).count, 1, "no temp sibling left behind")
    }

    /// Volumes without `RENAME_EXCL` (exFAT, FAT, SMB, NFS): an exclusive
    /// rename of a file first reserves the destination name with `O_EXCL` and
    /// then renames over its own reservation. A folder falls back to
    /// check-then-rename. The copy's promote step and a plain rename both take
    /// this path. Runs on a throwaway exFAT image; skipped where hdiutil cannot
    /// provide one.
    func test_CopyAndRename_OnAnExFATVolume_WorkWithoutRenameExcl() async throws {
        let image = root.appendingPathComponent("exfat.dmg")
        let mount = root.appendingPathComponent("exfat-mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        func hdiutil(_ arguments: [String]) -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }
        guard hdiutil(["create", "-size", "16m", "-fs", "ExFAT", "-volname", "SCTest", "-quiet", image.path]) == 0,
              hdiutil(["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-quiet"]) == 0 else {
            throw XCTSkip("no exFAT image available on this machine")
        }
        defer { _ = hdiutil(["detach", mount.path, "-quiet", "-force"]) }

        let file = try makeSource("plain.txt", contents: "payload")
        let service = FileOperationService()
        let copied = try await service.copy(urls: [file], to: mount)
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(try String(contentsOf: mount.appendingPathComponent("plain.txt"), encoding: .utf8), "payload")
        try service.rename(item: item(at: mount.appendingPathComponent("plain.txt")), to: "renamed.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.appendingPathComponent("renamed.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mount.appendingPathComponent("plain.txt").path))
        // The exclusive semantics still hold: an existing name is not replaced.
        try POSIXFileSystem.createFile(in: mount, name: "taken.txt", contents: Data("keep".utf8))
        XCTAssertThrowsError(try POSIXFileSystem.rename(mount.appendingPathComponent("renamed.txt"),
                                                        toParent: mount, name: "taken.txt"))
        XCTAssertEqual(try String(contentsOf: mount.appendingPathComponent("taken.txt"), encoding: .utf8), "keep")
        // A failed rename leaves no reservation behind. Folders rename as well.
        XCTAssertThrowsError(try POSIXFileSystem.rename(mount.appendingPathComponent("missing.txt"),
                                                        toParent: mount, name: "ghost.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mount.appendingPathComponent("ghost.txt").path))
        try POSIXFileSystem.createDirectory(in: mount, name: "folder")
        try POSIXFileSystem.rename(mount.appendingPathComponent("folder"), toParent: mount, name: "folder2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.appendingPathComponent("folder2").path))
        XCTAssertThrowsError(try POSIXFileSystem.rename(mount.appendingPathComponent("folder2"),
                                                        toParent: mount, name: "taken.txt"))
        // Nested non-ASCII names: exFAT normalises names itself. The copied
        // entries stay reachable through Foundation URLs.
        let umlautFile = try makeSource("\(nfc).txt", contents: "ä")
        try POSIXFileSystem.createDirectory(in: src, name: "\(nfc)-dir")
        try POSIXFileSystem.createFile(in: src.appendingPathComponent("\(nfc)-dir"), name: "\(nfc)-inner.txt",
                                       contents: Data("i".utf8))
        let copiedUmlauts = try await service.copy(urls: [umlautFile, src.appendingPathComponent("\(nfc)-dir")], to: mount)
        XCTAssertEqual(copiedUmlauts, 2)
        XCTAssertEqual(try String(contentsOf: mount.appendingPathComponent("\(nfc).txt"), encoding: .utf8), "ä")
        XCTAssertEqual(try String(contentsOf: mount.appendingPathComponent("\(nfc)-dir/\(nfc)-inner.txt"),
                                  encoding: .utf8), "i")
    }

    /// A refused copy names the entry as the user knows it, not the staging
    /// name. An unreadable source says "could not be read".
    func test_CopyErrors_NameTheEntryAndTheRealReason() async throws {
        let file = try makeSource("plain.txt")
        let locked = dst.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let service = FileOperationService()
        service.allowCloneFastPath = false   // the chunked path creates the file itself
        do {
            _ = try await service.copy(urls: [file], to: locked)
            XCTFail("a read-only destination refuses the copy")
        } catch {
            let text = error.localizedDescription
            let expected = german ? "„plain.txt“ konnte in „locked“ nicht angelegt werden"
                                  : "“plain.txt” could not be created in “locked”"
            XCTAssertTrue(text.contains(expected), text)
            XCTAssertFalse(text.contains("inprogress"), "no staging name in the message: \(text)")
        }

        let secret = try makeSource("secret.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path) }
        do {
            _ = try await service.copy(urls: [secret], to: dst)
            XCTFail("an unreadable source refuses the copy")
        } catch {
            let expected = german ? "„secret.txt“ konnte nicht gelesen werden" : "“secret.txt” could not be read"
            XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
        }
    }

    /// The cache answers like the direct lookup and tolerates entries it has not seen.
    func test_StoredNameCache_MatchesDirectLookup() throws {
        _ = try makeSource("\(nfc).txt")
        let cache = StoredNameCache()
        let viaURL = src.appendingPathComponent("\(nfc).txt")
        XCTAssertEqual(Array(cache.storedName(of: viaURL).unicodeScalars), Array("\(nfc).txt".unicodeScalars))
        XCTAssertEqual(cache.storedName(of: viaURL), POSIXFileSystem.storedName(of: viaURL))
        XCTAssertEqual(cache.storedName(of: src.appendingPathComponent("missing.txt")), "missing.txt")
        _ = try makeSource("later.txt")
        XCTAssertEqual(cache.storedName(of: src.appendingPathComponent("later.txt")), "later.txt",
                       "an entry created after the folder was read falls back to the URL's component")
    }

    func test_Copy_KeepsNFC_ForFile_Folder_LinkAndNestedNames() async throws {
        let file = try makeSource("\(nfc).txt")
        try POSIXFileSystem.createDirectory(in: src, name: nfc)
        let folder = src.appendingPathComponent(nfc)
        try POSIXFileSystem.createFile(in: folder, name: "\(nfc)-inner.txt", contents: Data("y".utf8))
        try POSIXFileSystem.createDirectory(in: folder, name: "\(nfc)-sub")
        try POSIXFileSystem.createSymbolicLink(in: folder, name: "\(nfc)-link", destination: "\(nfc)-inner.txt")

        let service = FileOperationService()
        let copied = try await service.copy(urls: [file, folder], to: dst)
        XCTAssertEqual(copied, 2)

        assertStored("\(nfc).txt", in: dst)
        assertStored(nfc, in: dst)
        let copiedFolder = dst.appendingPathComponent(nfc)
        assertStored("\(nfc)-inner.txt", in: copiedFolder)
        assertStored("\(nfc)-sub", in: copiedFolder)
        assertStored("\(nfc)-link", in: copiedFolder)
        XCTAssertEqual(try String(contentsOf: copiedFolder.appendingPathComponent("\(nfc)-inner.txt"), encoding: .utf8), "y")
    }

    func test_Copy_KeepsADecomposedSourceDecomposed() async throws {
        let file = try makeSource("\(nfd).txt")
        _ = try await FileOperationService().copy(urls: [file], to: dst)
        assertStored("\(nfd).txt", in: dst)
    }

    func test_Copy_OverwritingAnExistingFile_KeepsNFC() async throws {
        let file = try makeSource("\(nfc).txt", contents: "new")
        try POSIXFileSystem.createFile(in: dst, name: "\(nfc).txt", contents: Data("old".utf8))
        let service = FileOperationService()
        _ = try await service.copy(urls: [file], to: dst, conflictResolver: { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        })
        assertStored("\(nfc).txt", in: dst)
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("\(nfc).txt"), encoding: .utf8), "new")
    }

    func test_Move_SameVolume_KeepsNFC() async throws {
        let file = try makeSource("\(nfc).txt")
        _ = try await FileOperationService().move(urls: [file], to: dst)
        assertStored("\(nfc).txt", in: dst)
        XCTAssertTrue(storedNames(in: src).isEmpty)
    }

    func test_Rename_CreateFolder_CreateFile_Duplicate_KeepNFC() async throws {
        let service = FileOperationService()
        let file = try makeSource("plain.txt")
        try service.rename(item: item(at: file), to: "\(nfc).txt")
        assertStored("\(nfc).txt", in: src)

        try service.createFolder(named: "\(nfc)-folder", in: src)
        assertStored("\(nfc)-folder", in: src)

        let created = try service.createFile(named: "\(nfc)-new.txt", contents: Data("t".utf8), in: src)
        XCTAssertEqual(created.lastPathComponent, "\(nfc)-new.txt")
        assertStored("\(nfc)-new.txt", in: src)
        XCTAssertEqual(try String(contentsOf: created, encoding: .utf8), "t")

        _ = try await service.duplicate(items: [item(at: src.appendingPathComponent("\(nfc).txt"))])
        assertStored(german ? "\(nfc) Kopie.txt" : "\(nfc) copy.txt", in: src)
    }
}
