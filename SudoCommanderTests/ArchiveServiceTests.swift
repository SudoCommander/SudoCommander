import XCTest
@testable import SudoCommander

/// Safety of packing, extracting and listing archives. Packing never overwrites an
/// existing destination. Neither packing nor extracting uses the local path of a
/// virtual archive URL. A failure or a cancel leaves no partial output, and
/// cancelling the task ends the tool process. Extracted items cannot escape the
/// staging folder, and `parseNameList` drops unsafe entry names.
final class ArchiveServiceTests: XCTestCase {

    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("archive-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func virtualURL(for local: URL) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "archive"
        parts.host = "test"
        parts.path = local.path
        return try XCTUnwrap(parts.url)
    }

    func test_Extract_UnrecognizedArchiveExplainsPossibleCausesInAppLanguage() async throws {
        let directory = try fixtureDirectory()
        let archive = directory.appendingPathComponent("Defekt.zip")
        let destination = directory.appendingPathComponent("output")
        let content = Data("KEIN ARCHIV\n".utf8)
        try content.write(to: archive)

        do {
            try await ArchiveService.extract(archive: archive, to: destination)
            XCTFail("Unrecognized archive must fail")
        } catch let error as ArchiveError {
            let german = Bundle.main.preferredLocalizations.first?.hasPrefix("de") == true
            let expected = german
                ? "Entpacken fehlgeschlagen: Archivformat nicht erkannt. "
                    + "Die Datei ist möglicherweise beschädigt oder das Format wird nicht unterstützt."
                : "Extract failed: Archive format not recognized. The file may be damaged or in an unsupported format."
            XCTAssertEqual(error.localizedDescription, expected)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: archive), content)
    }

    func test_Extract_InvalidGzip_RemovesOperationOwnedFolder() async throws {
        let directory = try fixtureDirectory()
        let archive = directory.appendingPathComponent("bad.gz")
        let destination = directory.appendingPathComponent("output")
        try Data("not gzip".utf8).write(to: archive)

        do {
            try await ArchiveService.extract(archive: archive, to: destination)
            XCTFail("Malformed gzip must fail")
        } catch is ArchiveError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        // Copy-out's extraction creates the folder for the ".gz" file itself — and removes it again.
        do {
            try await ArchiveService.extractListedEntries(of: archive, into: destination)
            XCTFail("Malformed gzip must fail")
        } catch is ArchiveError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func test_Pack_VirtualDestination_DoesNotWriteToItsLocalPath() async throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("file.txt")
        let localDestination = directory.appendingPathComponent("output.zip")
        try Data("test".utf8).write(to: file)

        do {
            try await ArchiveService.pack(items: [file], to: virtualURL(for: localDestination))
            XCTFail("An archive location must not be interpreted as a local output path")
        } catch is ArchiveError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDestination.path))
    }

    func test_Extract_VirtualSource_DoesNotReadItsLocalPath() async throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("file.txt")
        let archive = directory.appendingPathComponent("source.zip")
        let destination = directory.appendingPathComponent("output")
        try Data("test".utf8).write(to: file)
        try await ArchiveService.pack(items: [file], to: archive)

        do {
            try await ArchiveService.extract(archive: virtualURL(for: archive), to: destination)
            XCTFail("A virtual archive source must not be read from the local filesystem")
        } catch is ArchiveError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func test_Extract_ZipWithLeadingJunk_MatchesSuccessfulListing() async throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("file.txt")
        let archive = directory.appendingPathComponent("source.zip")
        let destination = directory.appendingPathComponent("output")
        try Data("payload".utf8).write(to: file)
        try await ArchiveService.pack(items: [file], to: archive)
        let contents = try Data(contentsOf: archive)
        try (Data("GARBAGEGARBAGE".utf8) + contents).write(to: archive)
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["file.txt"])

        try await ArchiveService.extract(archive: archive, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file.txt")), Data("payload".utf8))
    }

    func test_Pack_LeadingAtSign_ArchivesSelectedFileNotArchiveContents() async throws {
        let directory = try fixtureDirectory()
        let selected = directory.appendingPathComponent("@bundle.zip")
        let otherFile = directory.appendingPathComponent("unselected.txt")
        let otherArchive = directory.appendingPathComponent("bundle.zip")
        let output = directory.appendingPathComponent("output.zip")
        let extracted = directory.appendingPathComponent("extracted")
        try Data("selected payload".utf8).write(to: selected)
        try Data("not selected".utf8).write(to: otherFile)
        try await ArchiveService.pack(items: [otherFile], to: otherArchive)

        try await ArchiveService.pack(items: [selected], to: output)
        try await ArchiveService.extract(archive: output, to: extracted)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extracted.path), ["@bundle.zip"])
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("@bundle.zip")), Data("selected payload".utf8))
    }

    func test_Pack_DanglingDestinationLink_IsPreserved() async throws {
        let directory = try fixtureDirectory()
        let selected = directory.appendingPathComponent("file.txt")
        let output = directory.appendingPathComponent("output.zip")
        let absent = directory.appendingPathComponent("absent.zip")
        try Data("payload".utf8).write(to: selected)
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: absent)

        do {
            try await ArchiveService.pack(items: [selected], to: output)
            XCTFail("A pre-existing link is a destination conflict, even if its target is absent")
        } catch {
            // Expected conflict.
        }

        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: output.path), absent.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
    }

    func test_Pack_DestinationAppearsDuringCompression_IsNeverOverwrittenOrRemoved() async throws {
        let directory = try fixtureDirectory()
        let selected = directory.appendingPathComponent("file.txt")
        let output = directory.appendingPathComponent("output.zip")
        try Data("payload".utf8).write(to: selected)

        do {
            try await ArchiveService.pack(items: [selected], to: output, beforePublish: {
                try Data("concurrent writer".utf8).write(to: output)
            })
            XCTFail("Publishing must fail if another writer has claimed the destination")
        } catch is ArchiveError {
            // Expected conflict.
        }

        XCTAssertEqual(try Data(contentsOf: output), Data("concurrent writer".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["file.txt", "output.zip"])
    }

    func test_Pack_SourceFailure_LeavesNoFinalArchive() async throws {
        let directory = try fixtureDirectory()
        let missing = directory.appendingPathComponent("missing.txt")
        let output = directory.appendingPathComponent("output.zip")
        do {
            try await ArchiveService.pack(items: [missing], to: output)
            XCTFail("Missing source must fail")
        } catch is ArchiveError {
            // Expected read failure.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func test_Pack_PreservesTargetDirectoryACLInheritance() async throws {
        let directory = try fixtureDirectory()
        let target = directory.appendingPathComponent("shared")
        let selected = directory.appendingPathComponent("file.txt")
        let output = target.appendingPathComponent("output.zip")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: selected)
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow read,write,file_inherit", target.path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)

        try await ArchiveService.pack(items: [selected], to: output)

        let listing = Process()
        let pipe = Pipe()
        listing.executableURL = URL(fileURLWithPath: "/bin/ls")
        listing.arguments = ["-le", output.path]
        listing.standardOutput = pipe
        try listing.run()
        let permissions = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        listing.waitUntilExit()
        XCTAssertEqual(listing.terminationStatus, 0)
        XCTAssertTrue(permissions.contains("inherited allow read,write"), permissions)
    }

    func test_Pack_DestinationInsideSelection_DoesNotIncludeStagingArchive() async throws {
        let directory = try fixtureDirectory()
        let selected = directory.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: selected.appendingPathComponent("file.txt"))
        let output = selected.appendingPathComponent("output.zip")

        try await ArchiveService.pack(items: [selected], to: output)

        XCTAssertEqual(Set(try ArchiveService.listEntries(archive: output).map(\.path)), ["selected/", "selected/file.txt"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: selected.path)), ["file.txt", "output.zip"])
    }

    func test_Pack_CancelBeforePublish_LeavesNoFinalOrTemporaryArchive() async throws {
        let directory = try fixtureDirectory()
        let selected = directory.appendingPathComponent("file.txt")
        let output = directory.appendingPathComponent("output.zip")
        try Data("payload".utf8).write(to: selected)
        let task = Task {
            try await ArchiveService.pack(items: [selected], to: output, beforePublish: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            try await task.value
            XCTFail("Cancelled archive must not be published")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["file.txt"])
    }

    func test_ExtractedItem_DanglingLink_IsAvailableForCopyWithoutDereferencing() async throws {
        let directory = try fixtureDirectory()
        let link = directory.appendingPathComponent("dangling")
        let archive = directory.appendingPathComponent("links.zip")
        let staging = directory.appendingPathComponent("staging")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "absent")
        try await ArchiveService.pack(items: [link], to: archive)
        try await ArchiveService.extract(archive: archive, to: staging)

        let extracted = try XCTUnwrap(ArchiveService.extractedItem(relativePath: "dangling", in: staging))
        let copied = directory.appendingPathComponent("copied-link")
        try FileManager.default.moveItem(at: extracted, to: copied)

        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copied.path), "absent")
    }

    func test_ExtractedItem_IntermediateSymlinkCannotEscapeStaging() throws {
        let directory = try fixtureDirectory()
        let staging = directory.appendingPathComponent("staging")
        let outside = directory.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("keep.txt"))
        try FileManager.default.createSymbolicLink(at: staging.appendingPathComponent("alias"), withDestinationURL: outside)

        XCTAssertNil(try ArchiveService.extractedItem(relativePath: "alias/keep.txt", in: staging))
        XCTAssertNil(try ArchiveService.extractedItem(relativePath: "../outside/keep.txt", in: staging))
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("keep.txt")), Data("keep".utf8))
    }

    func testArchiveChildProcessIsTerminatedOnTaskCancellation() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        let started = Date()
        let task = Task {
            try await ArchiveService.runCancellableProcessForTesting(process)
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()

        do {
            try await task.value
            XCTFail("The archive process must abort on cancellation")
        } catch is CancellationError {
            // expected
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
    }

    // MARK: - parseNameList: sanitizing untrusted entry names

    func test_ParseNameList_NormalizesRelativeOperandsAndOmitsRootEntry() {
        let entries = ArchiveService.parseNameList("./file.txt\n./folder/\n./folder/./nested.txt\n./\n")
        XCTAssertEqual(entries.map(\.path), ["file.txt", "folder/", "folder/nested.txt"])
    }

    func testParseNameListKeepsNormalEntries() {
        let entries = ArchiveService.parseNameList("good.txt\nsub/\nsub/file.txt\n")
        XCTAssertEqual(entries.map(\.path), ["good.txt", "sub/", "sub/file.txt"])
        XCTAssertTrue(entries.first { $0.path == "sub/" }!.isDirectory)
        XCTAssertFalse(entries.first { $0.path == "good.txt" }!.isDirectory)
    }

    func testParseNameListDropsTraversalAndAbsolutePaths() {
        let raw = "good.txt\n../escape.txt\n/abs.txt\nsub/../../break.txt\nsub/file.txt\n"
        let entries = ArchiveService.parseNameList(raw).map(\.path)
        XCTAssertEqual(entries, ["good.txt", "sub/file.txt"])
        XCTAssertFalse(entries.contains { $0.contains("..") })
        XCTAssertFalse(entries.contains { $0.hasPrefix("/") })
    }

    func testParseNameListDropsControlAndNulCharacters() {
        // Embedded NUL or control character → discard (spoofing/C API).
        let raw = "ok.txt\nbad\u{0000}name.txt\ntab\tname.txt\n"
        let entries = ArchiveService.parseNameList(raw).map(\.path)
        XCTAssertEqual(entries, ["ok.txt"])
    }

    func testParseNameListStripsTrailingCarriageReturn() {
        // CRLF output: a trailing \r must not distort hasSuffix("/").
        let dir = ArchiveService.parseNameList("folder/\r\n").first
        XCTAssertEqual(dir?.path, "folder/")
        XCTAssertTrue(dir?.isDirectory ?? false)
        let file = ArchiveService.parseNameList("file.txt\r\n").first
        XCTAssertEqual(file?.path, "file.txt")
        XCTAssertFalse(file?.isDirectory ?? true)
    }

    func testParseNameListSkipsEmptyAndRootSlash() {
        let entries = ArchiveService.parseNameList("\n/\na.txt\n").map(\.path)
        XCTAssertEqual(entries, ["a.txt"])
    }

    // MARK: - listEntries: ZIPs with prepended junk bytes

    func testListEntriesToleratesTarWarningExitCode() throws {
        // A valid ZIP with prepended junk bytes must still list its entries.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("arch-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let a = tmp.appendingPathComponent("a.txt")
        let b = tmp.appendingPathComponent("b.txt")
        try "a".write(to: a, atomically: true, encoding: .utf8)
        try "b".write(to: b, atomically: true, encoding: .utf8)

        let zip = tmp.appendingPathComponent("clean.zip")
        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.arguments = ["-q", "-j", zip.path, a.path, b.path]
        zipProc.standardInput = FileHandle.nullDevice
        try zipProc.run()
        zipProc.waitUntilExit()
        try XCTSkipUnless(zipProc.terminationStatus == 0, "zip not available")

        let prefixed = tmp.appendingPathComponent("prefixed.zip")
        let junk = Data("GARBAGEGARBAGE".utf8)
        let body = try Data(contentsOf: zip)
        try (junk + body).write(to: prefixed)

        let entries = try ArchiveService.listEntries(archive: prefixed)
        XCTAssertEqual(Set(entries.map(\.path)), ["a.txt", "b.txt"])
    }

    func testListEntriesOnCleanZip() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("arch-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let a = tmp.appendingPathComponent("a.txt")
        try "a".write(to: a, atomically: true, encoding: .utf8)
        let zip = tmp.appendingPathComponent("clean.zip")
        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.arguments = ["-q", "-j", zip.path, a.path]
        zipProc.standardInput = FileHandle.nullDevice
        try zipProc.run()
        zipProc.waitUntilExit()
        try XCTSkipUnless(zipProc.terminationStatus == 0, "zip not available")

        let entries = try ArchiveService.listEntries(archive: zip)
        XCTAssertEqual(entries.map(\.path), ["a.txt"])
    }
}


/// Regression: archives of folders with accented names ("Résumé_Notes.zip")
/// showed mangled names ("?" for the accented letters) in the archive browser,
/// and copy-out found nothing. Apple's `unzip -Z1` mangles every UTF-8
/// continuation byte in 0x80–0x9F (ß, €, CJK, Cyrillic, NFD combining marks as
/// APFS stores them). Apple's `zip` never sets the UTF-8 name flag, so Windows
/// showed CP437 mojibake. Listing and packing therefore use libarchive (bsdtar).
final class ArchiveUnicodeNameTests: XCTestCase {

    private func makeTree() throws -> (root: URL, folder: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("arch-unicode-\(UUID().uuidString)")
        // NFD spelling on purpose, as in the original bug report.
        // U+0301 is CC 81 in UTF-8: a continuation byte in 0x80–0x9F.
        let nfdName = "Re\u{0301}sume\u{0301}_Notes"
        let folder = root.appendingPathComponent(nfdName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        try Data("1".utf8).write(to: folder.appendingPathComponent("ß-file.txt"))
        try Data("2".utf8).write(to: folder.appendingPathComponent("sub/日本.txt"))
        try Data("3".utf8).write(to: folder.appendingPathComponent("€-Дата.txt"))
        // Relative link target (createSymbolicLink(at:withDestinationURL:)
        // would absolutize it via fileURLWithPath).
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("link").path,
            withDestinationPath: "ß-file.txt")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, folder)
    }

    /// Whether each local file header sets the UTF-8 name flag (bit 11).
    private func utf8Flags(in zip: URL) throws -> [Bool] {
        let d = try Data(contentsOf: zip)
        let sig: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        var flags: [Bool] = []
        var i = 0
        let bytes = [UInt8](d)
        while i + 30 <= bytes.count {
            if Array(bytes[i..<i+4]) == sig {
                let flag = UInt16(bytes[i+6]) | (UInt16(bytes[i+7]) << 8)
                flags.append(flag & 0x0800 != 0)
                let nameLen = Int(bytes[i+26]) | (Int(bytes[i+27]) << 8)
                let extraLen = Int(bytes[i+28]) | (Int(bytes[i+29]) << 8)
                i += 30 + nameLen + extraLen
            } else {
                i += 1
            }
        }
        return flags
    }

    func test_Pack_SetsUTF8NameFlagOnEveryEntry() async throws {
        let (root, folder) = try makeTree()
        let zip = root.appendingPathComponent("out.zip")
        try await ArchiveService.pack(items: [folder], to: zip)
        let flags = try utf8Flags(in: zip)
        XCTAssertGreaterThanOrEqual(flags.count, 5, "all entries found")
        XCTAssertTrue(flags.allSatisfy { $0 }, "UTF-8 flag (bit 11) must be set on every entry")
    }

    func test_ListEntries_ReturnsExactUnicodeNames() async throws {
        let (root, folder) = try makeTree()
        let zip = root.appendingPathComponent("out.zip")
        try await ArchiveService.pack(items: [folder], to: zip)

        let names = Set(try ArchiveService.listEntries(archive: zip).map(\.path))
        let top = "Re\u{0301}sume\u{0301}_Notes"
        for expected in ["\(top)/", "\(top)/ß-file.txt", "\(top)/sub/日本.txt", "\(top)/€-Дата.txt", "\(top)/link"] {
            XCTAssertTrue(names.contains(expected), "missing or mangled: \(expected) — got \(names)")
        }
        XCTAssertFalse(names.contains { $0.contains("\u{FFFD}") || $0.contains("?") },
                       "no name may contain U+FFFD or ?")
    }

    func test_Extract_RoundTripKeepsNamesAndSymlink() async throws {
        let (root, folder) = try makeTree()
        let zip = root.appendingPathComponent("out.zip")
        try await ArchiveService.pack(items: [folder], to: zip)
        let dest = root.appendingPathComponent("dest")
        try await ArchiveService.extract(archive: zip, to: dest)

        let extracted = dest.appendingPathComponent("Résumé_Notes")   // NFC lookup — APFS resolves
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("ß-file.txt"), encoding: .utf8), "1")
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("sub/日本.txt"), encoding: .utf8), "2")
        let linkDest = try FileManager.default.destinationOfSymbolicLink(
            atPath: extracted.appendingPathComponent("link").path)
        XCTAssertEqual(linkDest, "ß-file.txt", "symlink must stay a symlink")
        // No AppleDouble junk.
        let all = try FileManager.default.subpathsOfDirectory(atPath: dest.path)
        XCTAssertFalse(all.contains { $0.contains("__MACOSX") || ($0 as NSString).lastPathComponent.hasPrefix("._") },
                       "no ._/__MACOSX junk entries")
    }

    /// An archive with a single root folder yields that folder, not a second
    /// level with the archive's name; anything else stays as extracted.
    func test_LiftingSingleRootFolder_LiftsIt_AndLeavesMixedContentAlone() async throws {
        let (root, folder) = try makeTree()
        let zip = root.appendingPathComponent("out.zip")
        try await ArchiveService.pack(items: [folder], to: zip)
        let dest = root.appendingPathComponent("out")
        try await ArchiveService.extract(archive: zip, to: dest)

        let lifted = try ArchiveService.liftingSingleRootFolder(of: dest)
        XCTAssertEqual(lifted.deletingLastPathComponent().standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertNotEqual(lifted.lastPathComponent, "out", "the root folder's own name is used")
        XCTAssertTrue(lifted.lastPathComponent.hasPrefix("R"), "the original folder exists next to it, so a free name: \(lifted.lastPathComponent)")
        XCTAssertEqual(try String(contentsOf: lifted.appendingPathComponent("ß-file.txt"), encoding: .utf8), "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "the empty extraction folder is gone")

        let mixed = root.appendingPathComponent("mixed")
        try FileManager.default.createDirectory(at: mixed.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mixed.appendingPathComponent("b.txt"))
        XCTAssertEqual(try ArchiveService.liftingSingleRootFolder(of: mixed), mixed, "two entries: nothing to lift")
    }

    /// The exact archive class the user hit: created by Apple's zip (no
    /// UTF-8 flag, NFD name). Listing must still yield the correct name.
    func test_ListEntries_LegacyAppleZipWithoutFlag_StillCorrect() throws {
        let (root, folder) = try makeTree()
        let zip = root.appendingPathComponent("legacy.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = root
        proc.arguments = ["-r", "-y", "-q", zip.path, "--", folder.lastPathComponent]
        proc.standardInput = FileHandle.nullDevice
        try proc.run(); proc.waitUntilExit()
        try XCTSkipUnless(proc.terminationStatus == 0, "zip not available")

        let names = try ArchiveService.listEntries(archive: zip).map(\.path)
        XCTAssertTrue(names.contains("Re\u{0301}sume\u{0301}_Notes/ß-file.txt"), "got \(names)")
        XCTAssertFalse(names.contains { $0.contains("\u{FFFD}") })
    }
}

// MARK: - tar -tv listing: sizes, dates and kinds

/// A local date in the Gregorian calendar and the current time zone — the frame in
/// which tar prints its listing and the parser rebuilds the dates.
private func localDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

/// Parsing of `tar -tv` output and listings of real archives: size, modification
/// date and entry type (folder, symbolic link, hard link, executable) per entry.
final class ArchiveVerboseListingTests: XCTestCase {

    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("archive-verbose-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func byPath(_ entries: [ArchiveEntry]) -> [String: ArchiveEntry] {
        Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: parseVerboseList — crafted lines with a fixed "now"

    func test_ParseVerboseList_ReadsSizeDateAndNames() throws {
        let now = localDate(2026, 10, 7, 12, 0)
        let text = """
        drwxr-xr-x  0 501    0           0 Oct  7 11:44 ./
        -rw-r--r--  0 501    0        4321 Oct  7 11:44 ./agenda.md
        -rw-r--r--  0 501    0     4608000 Jan  2  1990 ./photos/with space.jpg
        -rw-r--r--  0 user   staff       1 Mar  5  2019 ./ß-Ümlaut 日本.txt
        -rwxr-xr-x+ 0 user   staff      10 Oct  7 11:44 ./tool
        drwxr-xr-x  0 user   staff       0 Jun  1  2024 ./photos

        """
        let entries = try XCTUnwrap(ArchiveService.parseVerboseList(text, now: now))
        XCTAssertEqual(entries.map(\.path), ["agenda.md", "photos/with space.jpg", "ß-Ümlaut 日本.txt", "tool", "photos/"],
                       "the archive root './' is dropped, a 'd' entry without trailing slash becomes a directory")
        let entry = byPath(entries)
        let agenda = try XCTUnwrap(entry["agenda.md"])
        XCTAssertEqual(agenda.size, 4321)
        XCTAssertEqual(agenda.modificationDate, localDate(2026, 10, 7, 11, 44))
        XCTAssertFalse(agenda.modificationDateIsDayOnly)
        XCTAssertFalse(agenda.isExecutable)
        XCTAssertFalse(agenda.isSymbolicLink)
        let photo = try XCTUnwrap(entry["photos/with space.jpg"])
        XCTAssertEqual(photo.size, 4_608_000)
        XCTAssertEqual(photo.modificationDate, localDate(1990, 1, 2))
        XCTAssertTrue(photo.modificationDateIsDayOnly, "tar's year form carries no time of day")
        XCTAssertEqual(entry["ß-Ümlaut 日本.txt"]?.modificationDate, localDate(2019, 3, 5))
        let tool = try XCTUnwrap(entry["tool"])
        XCTAssertTrue(tool.isExecutable)
        XCTAssertEqual(tool.size, 10, "the ACL marker '+' in the mode must not disturb parsing")
        let photos = try XCTUnwrap(entry["photos/"])
        XCTAssertTrue(photos.isDirectory)
        XCTAssertNil(photos.size)
        XCTAssertEqual(photos.modificationDate, localDate(2024, 6, 1))
    }

    func test_ParseVerboseList_LinksEscapesAndTrickyNames() throws {
        let now = localDate(2026, 10, 7, 12, 0)
        let text = """
        -rw-r--r--  0 501    0        4321 Oct  7 11:44 ./agenda.md
        lrwxr-xr-x  0 501    0           0 Oct  7 11:44 ./link -> agenda.md
        -rw-r--r--  0 501    0           1 Oct  7 11:44 ./arrow -> name.txt
        hrw-r--r--  0 user   wheel       0 Oct  7 11:44 ./copy.md link to ./agenda.md
        -rw-r--r--  0 501    0           1 Oct  7 11:44 ./back\\\\slash.txt
        -rw-r--r--  0 501    0           1 Oct  7 11:44 ./R\\351sum\\351.txt
        -rw-r--r--  0 501    0           1 Oct  7 11:44 ./new\\nline.txt
        crw-rw-rw-  0 root   wheel     3,2 Oct  7 11:44 ./dev/null
        -rw-r--r--  0 501    0           7 Oct  7 11:44 ./meeting 12 Jan 15 2024 notes.txt
        -rw-r--r--  0 Ann Lee staff       5 Oct  7 11:44 ./spaced user.txt

        """
        let entry = byPath(try XCTUnwrap(ArchiveService.parseVerboseList(text, now: now)))
        let link = try XCTUnwrap(entry["link"], "the ' -> target' suffix of a symbolic link is not part of its name")
        XCTAssertTrue(link.isSymbolicLink)
        XCTAssertNil(link.size)
        XCTAssertEqual(entry["arrow -> name.txt"]?.size, 1, "a regular file keeps ' -> ' in its name")
        let copy = try XCTUnwrap(entry["copy.md"], "the ' link to target' suffix of a hard link is not part of its name")
        XCTAssertEqual(copy.size, 4321, "a hard link takes its target's size")
        XCTAssertFalse(copy.isSymbolicLink)
        XCTAssertEqual(entry["back\\slash.txt"]?.size, 1, "bsdtar prints a literal backslash as two")
        XCTAssertEqual(entry["R\u{FFFD}sum\u{FFFD}.txt"]?.size, 1, "octal escapes become bytes; invalid UTF-8 becomes U+FFFD")
        XCTAssertFalse(entry.keys.contains { $0.hasSuffix("line.txt") }, "a name with a control character is dropped")
        let device = try XCTUnwrap(entry["dev/null"])
        XCTAssertNil(device.size, "device nodes print major,minor instead of a size")
        XCTAssertEqual(entry["meeting 12 Jan 15 2024 notes.txt"]?.size, 7,
                       "the metadata is the leftmost match, so a date-like name stays intact")
        XCTAssertEqual(entry["spaced user.txt"]?.size, 5, "a user name with a space")
    }

    func test_ParseVerboseList_YearOfRecentEntriesIsTheClosestOne() throws {
        // Within half a year tar prints "Mon DD HH:MM" without a year.
        let january = localDate(2026, 1, 10, 12, 0)
        let text = """
        -rw-r--r--  0 501    0           1 Dec 28 10:00 ./last-year.txt
        -rw-r--r--  0 501    0           1 Feb  3 09:30 ./this-year.txt

        """
        let entry = byPath(try XCTUnwrap(ArchiveService.parseVerboseList(text, now: january)))
        XCTAssertEqual(entry["last-year.txt"]?.modificationDate, localDate(2025, 12, 28, 10, 0))
        XCTAssertEqual(entry["this-year.txt"]?.modificationDate, localDate(2026, 2, 3, 9, 30))
        // Forward across New Year (clock skew, mtimes in the near future).
        let december = localDate(2025, 12, 20, 12, 0)
        let ahead = byPath(try XCTUnwrap(ArchiveService.parseVerboseList(
            "-rw-r--r--  0 501    0           1 Jan  5 08:00 ./soon.txt\n", now: december)))
        XCTAssertEqual(ahead["soon.txt"]?.modificationDate, localDate(2026, 1, 5, 8, 0))
    }

    func test_ParseVerboseList_UnexpectedShapeReturnsNilForFallback() {
        XCTAssertNil(ArchiveService.parseVerboseList("agenda.md\nphotos/\n"), "name-only output is not a verbose listing")
        XCTAssertNil(ArchiveService.parseVerboseList("-rw-r--r--  0 501    0          12 Oct  7 11:44\n"), "no name")
        XCTAssertEqual(ArchiveService.parseVerboseList("")?.count, 0, "an empty archive lists nothing — still a valid result")
    }

    func test_ParseNameList_UnescapesBackslashes() {
        XCTAssertEqual(ArchiveService.parseNameList("back\\\\slash.txt\n").map(\.path), ["back\\slash.txt"])
    }

    // MARK: listEntries — real archives

    func test_ListEntries_Zip_ReportsSizesDatesAndNames() throws {
        let directory = try fixtureDirectory()
        let zip = directory.appendingPathComponent("fixture.zip")
        // Three days ago at 10:30 → within half a year, so tar prints the time and
        // the parser has to infer the year (also right after New Year).
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.dateComponents([.year, .month, .day], from: Date())
        let recent = try XCTUnwrap(calendar.date(byAdding: .day, value: -3,
                                                 to: localDate(today.year!, today.month!, today.day!, 10, 30)))
        let recentDay = calendar.dateComponents([.year, .month, .day], from: recent)
        let recentStamp = "(\(recentDay.year!), \(recentDay.month!), \(recentDay.day!), 10, 30, 0)"
        // Python's zipfile writes exact DOS timestamps (local time), unlike `zip`,
        // which takes them from the file system.
        let script = """
        import sys, zipfile
        with zipfile.ZipFile(sys.argv[1], "w") as z:
            z.writestr(zipfile.ZipInfo("with space.txt", date_time=(2001, 2, 3, 4, 5, 6)), b"x" * 1234)
            z.writestr(zipfile.ZipInfo("ß-Ümlaut 日本.txt", date_time=\(recentStamp)), b"y" * 7)
            z.writestr(zipfile.ZipInfo("photos/", date_time=(2022, 12, 31, 23, 59, 58)), b"")
            z.writestr(zipfile.ZipInfo("photos/group-photo.jpg", date_time=(2024, 6, 1, 12, 0, 0)), b"z" * 430000)
        """
        try XCTSkipUnless(try run("/usr/bin/python3", ["-c", script, zip.path]) == 0, "python3 not available")

        let entry = byPath(try ArchiveService.listEntries(archive: zip))
        XCTAssertEqual(Set(entry.keys), ["with space.txt", "ß-Ümlaut 日本.txt", "photos/", "photos/group-photo.jpg"])
        let spaced = try XCTUnwrap(entry["with space.txt"])
        XCTAssertEqual(spaced.size, 1234)
        XCTAssertEqual(spaced.modificationDate, localDate(2001, 2, 3))
        XCTAssertTrue(spaced.modificationDateIsDayOnly)
        let unicode = try XCTUnwrap(entry["ß-Ümlaut 日本.txt"])
        XCTAssertEqual(unicode.size, 7)
        XCTAssertEqual(unicode.modificationDate, recent)
        XCTAssertFalse(unicode.modificationDateIsDayOnly)
        let folder = try XCTUnwrap(entry["photos/"])
        XCTAssertTrue(folder.isDirectory)
        XCTAssertNil(folder.size)
        XCTAssertEqual(folder.modificationDate, localDate(2022, 12, 31))
        XCTAssertEqual(entry["photos/group-photo.jpg"]?.size, 430_000)
    }

    func test_ListEntries_Tar_ReportsLinksExecutablesAndOldDates() throws {
        let directory = try fixtureDirectory()
        let source = directory.appendingPathComponent("src", isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("hello agenda".utf8).write(to: source.appendingPathComponent("agenda.md"))
        let tool = source.appendingPathComponent("tool")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        try fileManager.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "agenda.md")
        try fileManager.linkItem(atPath: source.appendingPathComponent("agenda.md").path,
                                 toPath: source.appendingPathComponent("copy.md").path)
        let old = source.appendingPathComponent("sub/old.txt")
        try Data("old".utf8).write(to: old)
        try fileManager.setAttributes([.modificationDate: localDate(2019, 3, 5, 10, 11)], ofItemAtPath: old.path)
        let tar = directory.appendingPathComponent("fixture.tar")
        XCTAssertEqual(try run("/usr/bin/tar", ["-cf", tar.path, "-C", source.path, "--", "."]), 0)

        let entry = byPath(try ArchiveService.listEntries(archive: tar))
        XCTAssertEqual(Set(entry.keys), ["agenda.md", "tool", "link", "copy.md", "sub/", "sub/old.txt"])
        XCTAssertEqual(entry["agenda.md"]?.size, 12)
        XCTAssertEqual(entry["copy.md"]?.size, 12, "whichever name tar stored as the hard link takes the other's size")
        let executable = try XCTUnwrap(entry["tool"])
        XCTAssertTrue(executable.isExecutable)
        XCTAssertEqual(executable.size, 10)
        let link = try XCTUnwrap(entry["link"])
        XCTAssertTrue(link.isSymbolicLink)
        XCTAssertNil(link.size)
        XCTAssertFalse(link.isDirectory)
        let oldEntry = try XCTUnwrap(entry["sub/old.txt"])
        XCTAssertEqual(oldEntry.size, 3)
        XCTAssertEqual(oldEntry.modificationDate, localDate(2019, 3, 5), "older than half a year: tar prints the day only")
        XCTAssertTrue(oldEntry.modificationDateIsDayOnly)
        XCTAssertTrue(entry["sub/"]?.isDirectory ?? false)
    }

    func test_ListEntries_Gz_StillListsTheSingleFileWithoutMetadata() throws {
        let directory = try fixtureDirectory()
        let file = directory.appendingPathComponent("notes.txt")
        try Data("gzip me".utf8).write(to: file)
        XCTAssertEqual(try run("/usr/bin/gzip", [file.path]), 0)

        let entries = try ArchiveService.listEntries(archive: directory.appendingPathComponent("notes.txt.gz"))

        XCTAssertEqual(entries, [ArchiveEntry(path: "notes.txt", isDirectory: false, size: nil)])
    }
}

/// Archive rows built from the entry list: size, date, day-only rendering and the
/// Finder kind — the same strings a local file of that name shows in the file list.
@MainActor
final class ArchiveLevelItemsTests: XCTestCase {

    /// The Finder kind of a real file or folder with that name, as `DirectoryLister` reads it.
    private func localKind(_ name: String, directory: Bool = false, executable: Bool = false) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(name, isDirectory: directory)
        if directory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } else {
            let attributes: [FileAttributeKey: Any]? = executable ? [.posixPermissions: 0o755] : nil
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: attributes))
        }
        return try XCTUnwrap(url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription)
    }

    private func itemsByName(_ items: [FileItem]) -> [String: FileItem] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
    }

    func test_ArchiveItems_ShowSizeDateAndFinderKind() throws {
        var agenda = ArchiveEntry(path: "agenda.md", isDirectory: false, size: 4321)
        agenda.modificationDate = localDate(2026, 3, 3, 12, 0)
        let budget = ArchiveEntry(path: "budget.csv", isDirectory: false, size: 88)
        let readme = ArchiveEntry(path: "README", isDirectory: false, size: 5)
        var tool = ArchiveEntry(path: "tool", isDirectory: false, size: 10)
        tool.isExecutable = true
        var link = ArchiveEntry(path: "link", isDirectory: false, size: nil)
        link.isSymbolicLink = true
        var photos = ArchiveEntry(path: "photos/", isDirectory: true, size: nil)
        photos.modificationDate = localDate(2024, 6, 1)
        photos.modificationDateIsDayOnly = true
        var old = ArchiveEntry(path: "photos/old.csv", isDirectory: false, size: 10)
        old.modificationDate = localDate(2019, 3, 5)
        old.modificationDateIsDayOnly = true
        let plist = ArchiveEntry(path: "Tool.app/Contents/Info.plist", isDirectory: false, size: 1)
        let root = ArchiveLocation.mount(fileURL: URL(fileURLWithPath: "/Users/me/Team Offsite.zip"),
                                         entries: [agenda, budget, readme, tool, link, photos, old, plist])

        let items = itemsByName(PanelViewModel.archiveItems(for: root))

        XCTAssertEqual(items["agenda.md"]?.size, 4321)
        XCTAssertEqual(items["agenda.md"]?.modificationDate, localDate(2026, 3, 3, 12, 0))
        XCTAssertEqual(items["agenda.md"]?.typeDescription, try localKind("agenda.md"))
        XCTAssertEqual(items["budget.csv"]?.typeDescription, try localKind("budget.csv"))
        XCTAssertEqual(items["README"]?.typeDescription, try localKind("README"))
        XCTAssertEqual(items["tool"]?.typeDescription, try localKind("tool", executable: true))
        XCTAssertEqual(items["link"]?.kind, .symbolicLink)
        XCTAssertEqual(items["link"]?.typeDescription, String(localized: "Alias"))
        XCTAssertNil(items["link"]?.size)
        XCTAssertEqual(items["photos"]?.modificationDate, localDate(2024, 6, 1), "an explicit folder entry carries its date")
        XCTAssertEqual(items["photos"]?.typeDescription, try localKind("photos", directory: true))
        XCTAssertEqual(items["Tool.app"]?.typeDescription, try localKind("Tool.app", directory: true))
        XCTAssertTrue(items["Tool.app"]?.isDirectoryLike ?? false, "a bundle inside an archive stays navigable")
        XCTAssertNil(items["Tool.app"]?.modificationDate, "a folder inferred from deeper paths has no date")

        let withTime = DateFormatter()
        withTime.dateStyle = .short
        withTime.timeStyle = .short
        XCTAssertEqual(items["agenda.md"]?.modificationDescription, withTime.string(from: localDate(2026, 3, 3, 12, 0)))

        let photosLevel = itemsByName(PanelViewModel.archiveItems(for: root.appendingPathComponent("photos", isDirectory: true)))
        let oldItem = try XCTUnwrap(photosLevel["old.csv"])
        XCTAssertEqual(oldItem.size, 10)
        XCTAssertTrue(oldItem.modificationDateIsDayOnly)
        let dayOnly = DateFormatter()
        dayOnly.dateStyle = .short
        dayOnly.timeStyle = .none
        XCTAssertEqual(oldItem.modificationDescription, dayOnly.string(from: localDate(2019, 3, 5)),
                       "no made-up 00:00 for a date tar printed without a time")
    }

    /// Beyond the per-level budget, extensionless files get the generic kind for their
    /// execute bit instead of one LaunchServices probe per name — a level with thousands
    /// of hash-named files must not stall the main thread.
    func test_ArchiveItems_ManyExtensionlessFiles_UseGenericKind() throws {
        var entries = (0...PanelViewModel.fullNameKindBudget).map {
            ArchiveEntry(path: "blob\($0)", isDirectory: false, size: 1)
        }
        entries.append(ArchiveEntry(path: "README", isDirectory: false, size: 5))
        var tool = ArchiveEntry(path: "tool", isDirectory: false, size: 10)
        tool.isExecutable = true
        entries.append(tool)
        entries.append(ArchiveEntry(path: "notes.md", isDirectory: false, size: 3))
        let root = ArchiveLocation.mount(fileURL: URL(fileURLWithPath: "/Users/me/blobs.tar"), entries: entries)

        let items = itemsByName(PanelViewModel.archiveItems(for: root))

        let generic = FileItem.standardTypeDescription(forName: "item", isDirectoryLike: false)
        let genericExecutable = FileItem.standardTypeDescription(forName: "item", isDirectoryLike: false, isExecutable: true)
        XCTAssertEqual(items["README"]?.typeDescription, generic, "over budget: no per-name lookup")
        XCTAssertEqual(items["blob0"]?.typeDescription, generic)
        XCTAssertEqual(items["tool"]?.typeDescription, genericExecutable, "the execute bit still counts")
        XCTAssertEqual(items["notes.md"]?.typeDescription, try localKind("notes.md"), "files with an extension are unaffected")
    }
}

/// Stored entry names and single-file gzip archives. Packed ZIPs store names without
/// the "./" that keeps a leading "@" literal. A single ".gz" unpacks into the file
/// "notes.txt", not into a folder "notes.txt/notes.txt".
final class ArchiveEntryNamesAndGzipTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("entry-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func test_Pack_StoresEntryNamesWithoutDotSlash() async throws {
        let folder = directory.appendingPathComponent("Team Offsite", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("photos"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("agenda.md"))
        try Data("p".utf8).write(to: folder.appendingPathComponent("photos/x.jpg"))
        let atFile = directory.appendingPathComponent("@notes.txt")
        try Data("n".utf8).write(to: atFile)
        let output = directory.appendingPathComponent("out.zip")

        try await ArchiveService.pack(items: [folder, atFile], to: output)

        let listed = try run("/usr/bin/tar", ["-tf", output.path]).output.split(separator: "\n").map(String.init)
        XCTAssertFalse(listed.contains { $0.hasPrefix("./") }, "no './' prefix in the stored names: \(listed)")
        XCTAssertTrue(listed.contains("Team Offsite/agenda.md"), "\(listed)")
        XCTAssertTrue(listed.contains("Team Offsite/photos/x.jpg"), "\(listed)")
        XCTAssertTrue(listed.contains("@notes.txt"), "a leading '@' stays a file name: \(listed)")
    }

    func test_Extract_SingleGzip_ProducesTheFileNotAFolder() async throws {
        let file = directory.appendingPathComponent("notes.txt")
        try Data("gzip me".utf8).write(to: file)
        XCTAssertEqual(try run("/usr/bin/gzip", [file.path]).status, 0)   // leaves notes.txt.gz, removes notes.txt
        let archive = directory.appendingPathComponent("notes.txt.gz")
        let destination = directory.appendingPathComponent("notes.txt")

        try await ArchiveService.extract(archive: archive, to: destination)

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue, "the destination is the decompressed file itself")
        XCTAssertEqual(try Data(contentsOf: destination), Data("gzip me".utf8))
        // An existing destination is never overwritten.
        do {
            try await ArchiveService.extract(archive: archive, to: destination)
            XCTFail("extracting onto an existing file must fail")
        } catch {
            XCTAssertEqual(try Data(contentsOf: destination), Data("gzip me".utf8), "the existing file is untouched")
        }
    }

    @MainActor
    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 200) where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// F5 inside an opened ".gz" copies its single file out. Extract writes a ".gz" as
    /// the file itself, so copy-out's staging path is that file. Looking up the entry
    /// inside it failed with ENOTDIR ("The file … couldn't be opened").
    @MainActor
    func test_CopyOutOfOpenedGzip_CopiesTheFileIntoTheDestination() async throws {
        let file = directory.appendingPathComponent("notes.txt")
        try Data("gzip me".utf8).write(to: file)
        XCTAssertEqual(try run("/usr/bin/gzip", [file.path]).status, 0)
        let archive = directory.appendingPathComponent("notes.txt.gz")
        let destination = directory.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let suite = "ArchiveCopyOutTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let app = AppViewModel(
            testingLeft: PanelViewModel(side: .left, fallbackURL: directory, showHidden: false, persistence: persistence),
            right: PanelViewModel(side: .right, fallbackURL: destination, showHidden: false, persistence: persistence))
        var errors: [String] = []
        app.promptOverride = { _, _, defaultValue in defaultValue }   // "<out>/notes.txt"
        app.errorPresenterOverride = { errors.append($0.localizedDescription) }
        app.left.enterArchive(archive)
        try await waitUntil(seconds: 5) { app.left.isInArchive && app.left.items.contains { $0.name == "notes.txt" } }
        app.left.cursorID = app.left.items.first { $0.name == "notes.txt" }?.id

        app.perform(.copy)

        let copied = destination.appendingPathComponent("notes.txt")
        try await waitUntil(seconds: 10) {
            !app.isFileOperationActive && (FileManager.default.fileExists(atPath: copied.path) || !errors.isEmpty)
        }
        XCTAssertEqual(errors, [], "copy-out must not fail")
        XCTAssertEqual(try? Data(contentsOf: copied), Data("gzip me".utf8))
    }

    func test_Pack_PreservesDotSlashSymlinkTargets_AndArchiveNamingGuardsDotNames() async throws {
        let folder = directory.appendingPathComponent("sympack", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: folder.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("ref").path,
                                                   withDestinationPath: "./file.txt")
        let zipURL = directory.appendingPathComponent("sym.zip")
        try await ArchiveService.pack(items: [folder], to: zipURL)

        let extracted = directory.appendingPathComponent("unpacked", isDirectory: true)
        try await ArchiveService.extract(archive: zipURL, to: extracted)
        let target = try FileManager.default.destinationOfSymbolicLink(
            atPath: extracted.appendingPathComponent("sympack/ref").path)
        XCTAssertEqual(target, "./file.txt", "bsdtar -s must not strip './' from symlink targets")

        for dotArchive in [".zip", ".tar.gz", ".gz", "..gz", "...gz"] {
            let base = ArchiveNaming.baseName(URL(fileURLWithPath: "/tmp/\(dotArchive)"))
            XCTAssertFalse(base.isEmpty || base == "." || base == "..", "\(dotArchive) → \(base)")
        }
    }

    @MainActor
    func test_ValidatedArchiveFileName_RejectsTraversalAndEmpty() {
        XCTAssertNil(AppViewModel.validatedArchiveFileName(""))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("   "))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("."))
        XCTAssertNil(AppViewModel.validatedArchiveFileName(".."))
        XCTAssertNil(AppViewModel.validatedArchiveFileName(".zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("..zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("...zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("../escape.zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("sub/dir.zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName("bad\0name.zip"))
        XCTAssertNil(AppViewModel.validatedArchiveFileName(String(repeating: "a", count: 252)))
        XCTAssertEqual(AppViewModel.validatedArchiveFileName("archive"), "archive.zip")
        XCTAssertEqual(AppViewModel.validatedArchiveFileName("report.ZIP"), "report.ZIP")
    }

    @MainActor
    func test_ArchiveItems_DeduplicatesDuplicateFilePaths_KeepingLastEntry() throws {
        let archiveURL = directory.appendingPathComponent("dups.tar")
        try Data().write(to: archiveURL)
        let entries = [
            ArchiveEntry(path: "dup.txt", isDirectory: false, size: 10),
            ArchiveEntry(path: "dup.txt", isDirectory: false, size: 42),
            ArchiveEntry(path: "other.txt", isDirectory: false, size: 5)
        ]
        let root = ArchiveLocation.mount(fileURL: archiveURL, entries: entries)
        let items = PanelViewModel.archiveItems(for: root).filter { !$0.isParentEntry }
        XCTAssertEqual(items.count, 2, "duplicate paths must not yield duplicate IDs")
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        let dup = try XCTUnwrap(items.first { $0.name == "dup.txt" })
        XCTAssertEqual(dup.size, 42, "last entry wins, matching tar extraction")
    }
}

/// bsdtar's stderr reaches the user without its noise.
final class ArchiveToolOutputTests: XCTestCase {
    func test_CleanedToolOutput_PreservesUnrecognizedDetails() {
        let known = "Error opening archive: Unrecognized archive format"
        for detail in ["Error opening archive: Permission denied", known + " (code 17)", known + "\nAdditional detail"] {
            XCTAssertEqual(ArchiveService.cleanedToolOutput("tar: " + detail + "\n"), detail)
        }
    }

    func test_CleanedToolOutput_DropsNoiseAndKeepsTheReasons() {
        let raw = """
        tar: Refusing to extract ../evil.txt: Unknown error: -1
        tar: Path contains '..': Undefined error: 0
        tar: Error exit delayed from previous errors.

        """
        XCTAssertEqual(ArchiveService.cleanedToolOutput(raw),
                       "Refusing to extract ../evil.txt\nPath contains '..'")
        XCTAssertEqual(ArchiveService.cleanedToolOutput("tar: Removing leading '/' from member names\ntar: x: Cannot extract"),
                       "x: Cannot extract")
        XCTAssertEqual(ArchiveService.cleanedToolOutput("  \n"), "")
    }
}
