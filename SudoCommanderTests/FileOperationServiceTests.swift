import XCTest
@testable import SudoCommander

/// `FileOperationService` on real temporary folders: copy, move, rename, duplicate,
/// folder creation and Trash, with progress, cancellation and conflict decisions.
/// The behaviour on the real file system is what these tests check.
final class FileOperationServiceTests: XCTestCase {

    /// A case-only rename on the default case-insensitive APFS must change the
    /// spelling. It goes through a temp sibling. Before, the same-inode guard
    /// returned early, and the rename did nothing.
    func test_Rename_CaseOnly_ChangesSpelling() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("case-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ReadMe.md")
        try Data("x".utf8).write(to: url)
        let item = makeItem(at: url)

        try FileOperationService().rename(item: item, to: "README.md")

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names, ["README.md"],
                       "case-only rename must change the on-disk spelling")
    }

    func test_Rename_IdenticalName_IsNoOp() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("noop-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Same.txt")
        try Data("x".utf8).write(to: url)
        let item = makeItem(at: url)
        try FileOperationService().rename(item: item, to: "Same.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// The duplicate suffix is localized ("copy"). Duplicates created under the
    /// old German suffix ("Kopie") still count: the next number skips them.
    func test_DuplicateURL_CountsPastLegacyGermanSuffix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dup-suffix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Report.txt")
        try Data("x".utf8).write(to: source)
        let service = FileOperationService()

        let first = try service.nonConflictingDuplicateURL(for: source)
        let localizedSuffix = String(localized: "copy")
        XCTAssertEqual(first.lastPathComponent, "Report \(localizedSuffix).txt")

        // A legacy German duplicate occupies the first slot, so the next
        // candidate takes index 2.
        try Data("x".utf8).write(to: dir.appendingPathComponent("Report Kopie.txt"))
        let second = try service.nonConflictingDuplicateURL(for: source)
        XCTAssertEqual(second.lastPathComponent, "Report \(localizedSuffix) 2.txt")
    }
    private var sourceDir: URL!
    private var destDir: URL!
    private let service = FileOperationService()

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
        sourceDir = base.appendingPathComponent("FOS-source-\(UUID().uuidString)")
        destDir = base.appendingPathComponent("FOS-dest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sourceDir)
        try? FileManager.default.removeItem(at: destDir)
    }

    private func createFile(named name: String, in dir: URL, content: String = "hello") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeItem(at url: URL) -> FileItem {
        FileItem(
            id: url.path, url: url, name: url.lastPathComponent,
            displayName: url.lastPathComponent, kind: .regularFile,
            size: nil, modificationDate: nil, typeDescription: "",
            isHidden: false, isDirectoryLike: false
        )
    }

    // MARK: - copy(urls:to:)

    func test_CopyURL_CreatesFileAtDestination() async throws {
        let src = try createFile(named: "a.txt", in: sourceDir)
        let count = try await service.copy(urls: [src], to: destDir)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path))
    }

    func test_CopyURL_WithNameConflict_AppendsCounter() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir)
        _ = try createFile(named: "doc.txt", in: destDir, content: "existing")

        _ = try await service.copy(urls: [src], to: destDir)

        let original = destDir.appendingPathComponent("doc.txt")
        let renamed = destDir.appendingPathComponent("doc 2.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path),
                      "Existing file must not be overwritten")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path),
                      "the copy should be stored with a counter suffix")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "existing")
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "hello")
    }

    // MARK: - move(urls:to:)

    func test_MoveURL_RemovesSourceAndCreatesDestination() async throws {
        let src = try createFile(named: "old.txt", in: sourceDir, content: "data")
        let count = try await service.move(urls: [src], to: destDir)
        XCTAssertEqual(count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path),
                       "Source file must be gone after the move")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("old.txt").path))
    }

    // MARK: - createFolder(named:in:)

    func test_CreateFolder_CreatesDirectory() throws {
        try service.createFolder(named: "NewFolder", in: destDir)
        let created = destDir.appendingPathComponent("NewFolder")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    func test_CreateFolder_NameConflict_Throws() throws {
        try service.createFolder(named: "MyFolder", in: destDir)
        // A second call with the same name must throw — `createFolder`
        // generates NO counter (unlike copy/move).
        XCTAssertThrowsError(try service.createFolder(named: "MyFolder", in: destDir))
    }

    func test_CreateFolder_EmptyOrWhitespaceName_DoesNothing() throws {
        try service.createFolder(named: "   ", in: destDir)
        let contents = try FileManager.default.contentsOfDirectory(atPath: destDir.path)
        XCTAssertTrue(contents.isEmpty, "an empty name must not create a folder")
    }

    // MARK: - Path validation

    func test_CreateFolder_NameContainingSlash_Throws() throws {
        XCTAssertThrowsError(try service.createFolder(named: "evil/path", in: destDir))
    }

    func test_CreateFolder_NameIsDotDot_Throws() throws {
        XCTAssertThrowsError(try service.createFolder(named: "..", in: destDir))
    }

    func test_CreateFolder_NameIsSingleDot_Throws() throws {
        XCTAssertThrowsError(try service.createFolder(named: ".", in: destDir))
    }

    func test_CreateFolder_NameWithNullByte_Throws() throws {
        XCTAssertThrowsError(try service.createFolder(named: "a\0b", in: destDir))
    }

    func test_Rename_NameContainingSlash_Throws() throws {
        let src = try createFile(named: "orig.txt", in: sourceDir)
        let item = makeItem(at: src)
        XCTAssertThrowsError(try service.rename(item: item, to: "bad/name.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path))
    }

    // MARK: - Trash batch error

    func test_Trash_PartialFailure_ThrowsBatchError() async throws {
        // One real file + one invalid (non-existent → trashItem throws).
        let real = try createFile(named: "trashme.txt", in: sourceDir)
        let phantom = sourceDir.appendingPathComponent("does-not-exist.txt")
        let items = [makeItem(at: real), makeItem(at: phantom)]
        do {
            _ = try await service.trash(items: items)
            XCTFail("Expected FileOperationBatchError")
        } catch is FileOperationBatchError {
            // OK
        } catch {
            XCTFail("Expected FileOperationBatchError, got \(type(of: error))")
        }
        // The real file must have landed in the Trash by now (succeed-before-fail)
        XCTAssertFalse(FileManager.default.fileExists(atPath: real.path),
                       "the real file must be trashed despite the phantom failure")
    }

    // MARK: - Progress callback

    /// The progress callback must fire at least once per item with a 1-based
    /// `currentItem` and correct `totalItems`. For regular files
    /// there's additionally byte progress (can give multiple events per item).
    func test_CopyURL_ProgressCallback_FiresPerItem() async throws {
        let src1 = try createFile(named: "p1.txt", in: sourceDir)
        let src2 = try createFile(named: "p2.txt", in: sourceDir)
        let src3 = try createFile(named: "p3.txt", in: sourceDir)

        let collector = await MainActor.run { ProgressCollector() }
        _ = try await service.copy(urls: [src1, src2, src3], to: destDir) { snapshot in
            collector.events.append(snapshot)
        }
        let events = await MainActor.run { collector.events }
        XCTAssertGreaterThanOrEqual(events.count, 3, "at least one event per item")
        // The first event of each item must be 1-based and carry the correct name.
        let firstByItem = Dictionary(grouping: events, by: { $0.currentItem })
            .mapValues { $0.first! }
        XCTAssertEqual(firstByItem[1]?.itemName, "p1.txt")
        XCTAssertEqual(firstByItem[2]?.itemName, "p2.txt")
        XCTAssertEqual(firstByItem[3]?.itemName, "p3.txt")
        XCTAssertEqual(firstByItem[1]?.totalItems, 3)
    }

    // MARK: - Byte progress

    /// For regular files, byte progress is delivered — `bytesTotal` is
    /// the sum of all source files, `bytesDone` grows monotonically.
    func test_CopyURL_RegularFiles_HasBytesTotalAndIncreasingBytesDone() async throws {
        let a = try createFile(named: "ba.txt", in: sourceDir, content: "12345")    // 5 bytes
        let b = try createFile(named: "bb.txt", in: sourceDir, content: "1234567890") // 10 bytes

        let collector = await MainActor.run { ProgressCollector() }
        _ = try await service.copy(urls: [a, b], to: destDir) { snapshot in
            collector.events.append(snapshot)
        }
        let events = await MainActor.run { collector.events }
        let totals = Set(events.compactMap { $0.bytesTotal })
        XCTAssertEqual(totals, [15], "bytesTotal should be 5 + 10 = 15, the same in every event")
        let dones = events.map { $0.bytesDone }
        for i in 1..<dones.count {
            XCTAssertGreaterThanOrEqual(dones[i], dones[i-1], "bytesDone must grow monotonically")
        }
        XCTAssertEqual(dones.last, 15, "the last event should report bytesDone == bytesTotal")
    }

    /// A file larger than one chunk fires more than one byte-progress event:
    /// 5 MB at a `copyChunkSize` of 4 MB gives two chunks. The clone fast path is
    /// off, because a clone fires only one event.
    func test_CopyURL_LargeFile_FiresMultipleByteProgressEvents() async throws {
        let chunkedService = FileOperationService()
        chunkedService.allowCloneFastPath = false
        let url = sourceDir.appendingPathComponent("big.bin")
        let data = Data(repeating: 0xAB, count: 5 * 1024 * 1024)
        try data.write(to: url)

        let collector = await MainActor.run { ProgressCollector() }
        _ = try await chunkedService.copy(urls: [url], to: destDir) { snapshot in
            collector.events.append(snapshot)
        }
        let events = await MainActor.run { collector.events }
        // At least: 1 start event + 2 chunk events (for 5 MB at 4 MB chunks)
        XCTAssertGreaterThanOrEqual(events.count, 3, "expected an item event + chunked byte updates")
        let intermediateDones = events.dropFirst().dropLast().map(\.bytesDone)
        XCTAssertFalse(intermediateDones.isEmpty)
        XCTAssertTrue(intermediateDones.contains { $0 > 0 && $0 < 5 * 1024 * 1024 })
    }

    /// The chunked copy (clone fast path off) reproduces the content exactly: no
    /// truncated tail byte, no off-by-one.
    func test_CopyURL_LargeFile_ContentBitIdentical() async throws {
        let chunkedService = FileOperationService()
        chunkedService.allowCloneFastPath = false
        let url = sourceDir.appendingPathComponent("checksum.bin")
        // 5 MB + 13 bytes: the last chunk is a partial one.
        var data = Data(repeating: 0xCD, count: 5 * 1024 * 1024 + 13)
        for i in 0..<data.count where i % 1024 == 0 { data[i] = UInt8(i % 256) }
        try data.write(to: url)

        _ = try await chunkedService.copy(urls: [url], to: destDir)

        let copied = destDir.appendingPathComponent("checksum.bin")
        let copiedData = try Data(contentsOf: copied)
        XCTAssertEqual(copiedData.count, data.count)
        XCTAssertEqual(copiedData, data, "byte-exact copy expected")
    }

    /// Extended attributes (xattr) are preserved. They carry Finder tags and the
    /// quarantine flag (Gatekeeper), among others.
    func test_CopyURL_PreservesExtendedAttributes() async throws {
        let src = try createFile(named: "tagged.txt", in: sourceDir, content: "x")
        // A test attribute stands in for real ones such as Finder tags.
        let value = Data("test-tag".utf8)
        let path = src.path
        let result = value.withUnsafeBytes { buffer -> Int32 in
            guard let baseAddress = buffer.baseAddress else { return -1 }
            return setxattr(path, "com.apple.testtag", baseAddress, buffer.count, 0, 0)
        }
        XCTAssertEqual(result, 0, "setxattr setup failed")

        _ = try await service.copy(urls: [src], to: destDir)

        let dst = destDir.appendingPathComponent("tagged.txt")
        let bufSize = getxattr(dst.path, "com.apple.testtag", nil, 0, 0, 0)
        XCTAssertEqual(bufSize, 8, "xattr must be present in the copy (com.apple.testtag → 'test-tag', 8 bytes)")
    }

    // MARK: - Recursive dir copy with byte progress

    /// Directory copy: sub-file contents land at the target, hidden included,
    /// byte total is the sum of all sub-files.
    func test_CopyURL_Directory_RecursivelyCopiesContentsAndReportsBytes() async throws {
        let root = sourceDir.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        // 2 files, 1 hidden file, and 1 subfolder with 1 file
        try Data(repeating: 0x01, count: 1000).write(to: root.appendingPathComponent("a.bin"))
        try Data(repeating: 0x02, count: 2000).write(to: root.appendingPathComponent("b.bin"))
        try Data(repeating: 0x03, count: 500).write(to: root.appendingPathComponent(".hidden"))
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data(repeating: 0x04, count: 3000).write(to: sub.appendingPathComponent("c.bin"))
        let expectedTotal: Int64 = 1000 + 2000 + 500 + 3000

        let collector = await MainActor.run { ProgressCollector() }
        _ = try await service.copy(urls: [root], to: destDir) { snapshot in
            collector.events.append(snapshot)
        }

        // All sub-files at the target?
        let dst = destDir.appendingPathComponent("tree")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("a.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("b.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent(".hidden").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("sub/c.bin").path))

        // Progress events: bytesTotal must be reported consistently
        let events = await MainActor.run { collector.events }
        let totals = Set(events.compactMap { $0.bytesTotal })
        XCTAssertEqual(totals, [expectedTotal], "bytesTotal should be the sum of all sub-file sizes")
        // The last event reports all bytes done
        XCTAssertEqual(events.last?.bytesDone, expectedTotal)
    }

    /// Symlinks must NOT be followed — they are reproduced 1:1 as a symlink
    /// (quarantine bypass + infinite-loop protection).
    func test_CopyURL_Symlink_PreservedNotFollowed() async throws {
        let target = try createFile(named: "real.txt", in: sourceDir, content: "payload")
        let link = sourceDir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)

        _ = try await service.copy(urls: [link], to: destDir)

        let dstLink = destDir.appendingPathComponent("link.txt")
        let attrs = try FileManager.default.attributesOfItem(atPath: dstLink.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink,
                       "copied item must stay a symlink, not be resolved to the file")
    }

    /// A copied link keeps its own modification date, not the time of the copy.
    func test_CopyURL_Symlink_KeepsItsOwnModificationDate() async throws {
        let target = try createFile(named: "real.txt", in: sourceDir, content: "payload")
        let link = sourceDir.appendingPathComponent("dated-link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        var times = [timeval(tv_sec: 1_577_880_000, tv_usec: 0), timeval(tv_sec: 1_577_880_000, tv_usec: 0)]
        XCTAssertEqual(lutimes(link.path, &times), 0)

        _ = try await service.copy(urls: [link], to: destDir)

        let attrs = try FileManager.default.attributesOfItem(atPath: destDir.appendingPathComponent("dated-link.txt").path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual((attrs[.modificationDate] as? Date)?.timeIntervalSince1970, 1_577_880_000)
    }

    /// Directory structure with ≥3 nesting levels + bytes at each
    /// level → `bytesDone` must accumulate continuously, not restart per level.
    /// Verifies the `bytesBefore` pattern in the recursion.
    func test_CopyURL_DeepNesting_BytesDoneAccumulatesAcrossLevels() async throws {
        let root = sourceDir.appendingPathComponent("L0")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(repeating: 0xA0, count: 100).write(to: root.appendingPathComponent("a.bin"))    // 100 B
        let l1 = root.appendingPathComponent("L1")
        try FileManager.default.createDirectory(at: l1, withIntermediateDirectories: false)
        try Data(repeating: 0xA1, count: 200).write(to: l1.appendingPathComponent("b.bin"))      // 200 B
        let l2 = l1.appendingPathComponent("L2")
        try FileManager.default.createDirectory(at: l2, withIntermediateDirectories: false)
        try Data(repeating: 0xA2, count: 400).write(to: l2.appendingPathComponent("c.bin"))      // 400 B
        let l3 = l2.appendingPathComponent("L3")
        try FileManager.default.createDirectory(at: l3, withIntermediateDirectories: false)
        try Data(repeating: 0xA3, count: 800).write(to: l3.appendingPathComponent("d.bin"))      // 800 B
        let expected: Int64 = 100 + 200 + 400 + 800

        let collector = await MainActor.run { ProgressCollector() }
        _ = try await service.copy(urls: [root], to: destDir) { snapshot in
            collector.events.append(snapshot)
        }
        let events = await MainActor.run { collector.events }

        // bytesDone must not run backwards (verified: no reset per recursion).
        let dones = events.map(\.bytesDone)
        for i in 1..<dones.count {
            XCTAssertGreaterThanOrEqual(dones[i], dones[i-1],
                "bytesDone must grow monotonically, but at index \(i) it dropped \(dones[i-1]) → \(dones[i])")
        }
        XCTAssertEqual(dones.last, expected, "the last bytesDone must equal bytesTotal")
        // Structurally: all files exist at the destination.
        let dst = destDir.appendingPathComponent("L0")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("a.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("L1/b.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("L1/L2/c.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("L1/L2/L3/d.bin").path))
    }

    /// A cancel in the middle of copying a large folder leaves nothing behind. The
    /// temp sibling's partial tree is cleaned up, and the final path does not exist.
    ///
    /// The APFS clone fast path is off: in the same-volume temp folder a clone is
    /// instant, and the cancel could not land mid-copy.
    func test_CopyURL_CancelMidCopy_NoJunkAtDestination() async throws {
        let chunkedService = FileOperationService()
        chunkedService.allowCloneFastPath = false
        let root = sourceDir.appendingPathComponent("big-tree")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        // 1 large file: 80 MB random data → chunked I/O (4-MB blocks)
        // takes ~200-500 ms on modern SSDs = safe cancel corridor.
        // Random data prevents compression fast paths.
        var data = Data(count: 80 * 1024 * 1024)
        data.withUnsafeMutableBytes { buf in
            _ = SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
        }
        try data.write(to: root.appendingPathComponent("big.bin"))

        let task = Task { [chunkedService, destDir] in
            try await chunkedService.copy(urls: [root], to: destDir!)
        }
        // Wait briefly so the pre-walk + first chunk run, then cancel.
        try? await Task.sleep(nanoseconds: 50_000_000)  // 50 ms
        task.cancel()
        let result = await task.result

        // If cancel came too late (copy was already done) → accepted
        // race, the cleanup path is then not tested, but the final
        // path is legitimately there.
        switch result {
        case .success:
            let final = destDir.appendingPathComponent("big-tree")
            XCTAssertTrue(FileManager.default.fileExists(atPath: final.path),
                "If the cancel came too late, the final path must exist")
        case .failure(is CancellationError):
            // Expected path: cancel took effect mid-copy.
            let final = destDir.appendingPathComponent("big-tree")
            XCTAssertFalse(FileManager.default.fileExists(atPath: final.path),
                "on cancel mid-copy the final destination must not exist")
            // Temp sibling must be gone too (no .sudocommander-inprogress-* left behind)
            let dstContents = try FileManager.default.contentsOfDirectory(atPath: destDir.path)
            let temps = dstContents.filter { $0.hasPrefix(".sudocommander-inprogress-") }
            XCTAssertTrue(temps.isEmpty, "Temp sibling \(temps) must be cleaned up on cancel")
        case .failure(let err):
            XCTFail("unexpected error: \(err)")
        }
    }

    // MARK: - Cancellation

    /// Already cancelled before start: the first `Task.checkCancellation()` throws,
    /// no file is copied.
    func test_CopyURL_PreCancelled_ThrowsCancellationError_NoFilesCopied() async throws {
        let src1 = try createFile(named: "c1.txt", in: sourceDir)
        let src2 = try createFile(named: "c2.txt", in: sourceDir)

        let task = Task { [service, sourceDir, destDir] in
            try await service.copy(urls: [src1, src2], to: destDir!)
        }
        task.cancel()
        do {
            _ = try await task.value
            // Possible if the copy already finished before cancel took effect;
            // in that case the test is inherently racy — we accept both.
        } catch is CancellationError {
            // Expected path: no item copied
            let copied1 = destDir.appendingPathComponent("c1.txt")
            let copied2 = destDir.appendingPathComponent("c2.txt")
            XCTAssertFalse(FileManager.default.fileExists(atPath: copied1.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: copied2.path))
        } catch {
            XCTFail("Expected CancellationError, got \(type(of: error))")
        }
        _ = sourceDir
    }

    // MARK: - ConflictResolver

    func test_CopyURL_Resolver_Overwrite_ReplacesExistingContent() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        let dst = try createFile(named: "doc.txt", in: destDir, content: "old")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        _ = try await service.copy(urls: [src], to: destDir, conflictResolver: resolver)

        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path),
                      "the destination URL must still exist after the overwrite (same path)")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "new",
                       "Content must have been replaced by the source")
        // NO counter-suffix file created.
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("doc 2.txt").path))
    }

    func test_CopyItems_Resolver_Overwrite_Directory_MergesInsteadOfReplacing() async throws {
        // Merge semantics: overwriting a folder onto an
        // existing folder NEVER deletes the destination folder or its content.
        // Same-named files are replaced, new files are added, and everything
        // that exists only in the destination is preserved.
        let srcProj = sourceDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(
            at: srcProj.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "new".write(to: srcProj.appendingPathComponent("a_new.txt"),
                        atomically: true, encoding: .utf8)
        try "same-new".write(to: srcProj.appendingPathComponent("same.txt"),
                             atomically: true, encoding: .utf8)
        try "deep".write(to: srcProj.appendingPathComponent("sub/deep.txt"),
                         atomically: true, encoding: .utf8)

        let dstProj = destDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(
            at: dstProj.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "old".write(to: dstProj.appendingPathComponent("b_old.txt"),
                        atomically: true, encoding: .utf8)
        try "same-old".write(to: dstProj.appendingPathComponent("same.txt"),
                             atomically: true, encoding: .utf8)
        // The destination version is an hour older: same size and a date within
        // two seconds would count as unchanged and be skipped (ADR 0019).
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)],
                                              ofItemAtPath: dstProj.appendingPathComponent("same.txt").path)
        try "keep-deep".write(to: dstProj.appendingPathComponent("sub/keep.txt"),
                              atomically: true, encoding: .utf8)

        // Inode of the destination folder — proves the merge happens IN PLACE
        // (the folder is never deleted + recreated).
        let inodeBefore = try FileManager.default
            .attributesOfItem(atPath: dstProj.path)[.systemFileNumber] as? Int

        let item = FileItem(
            id: srcProj.path, url: srcProj, name: "Project",
            displayName: "Project", kind: .directory,
            size: nil, modificationDate: nil, typeDescription: "",
            isHidden: false, isDirectoryLike: true
        )
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        let count = try await service.copy(items: [item], to: destDir, conflictResolver: resolver)

        XCTAssertEqual(count, 1, "exactly one folder must have been merged successfully")
        // The core of the rule: destination-only content SURVIVES.
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("b_old.txt"), encoding: .utf8),
                       "old", "Destination-only file must be preserved")
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("sub/keep.txt"), encoding: .utf8),
                       "keep-deep", "a destination-only file inside a subfolder must be preserved")
        // Same-named file is replaced by the source version.
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("same.txt"), encoding: .utf8),
                       "same-new", "Same-named file must be replaced")
        // New content is added (incl. nested).
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("a_new.txt"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("sub/deep.txt"), encoding: .utf8), "deep")
        // No nesting (dst/Project/Project) and no temp junk left behind.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dstProj.appendingPathComponent("Project").path))
        let leftover = try FileManager.default.contentsOfDirectory(atPath: dstProj.path)
            .filter { $0.hasPrefix(".") }
        XCTAssertTrue(leftover.isEmpty, "no temp siblings at the destination: \(leftover)")
        // Folder itself was merged in place (same inode → never deleted).
        let inodeAfter = try FileManager.default
            .attributesOfItem(atPath: dstProj.path)[.systemFileNumber] as? Int
        XCTAssertEqual(inodeBefore, inodeAfter, "Destination folder must never be deleted/recreated")
        // Source untouched (copy, not move).
        XCTAssertTrue(FileManager.default.fileExists(atPath: srcProj.appendingPathComponent("a_new.txt").path))
    }

    func test_CopyURL_Overwrite_FileOntoExistingFolder_RefusedFolderProtection() async throws {
        // Folder protection: a FILE never replaces an existing FOLDER — even
        // with an explicit overwrite decision the folder + content stay intact.
        let srcFile = try createFile(named: "Project", in: sourceDir, content: "I am a file")
        let dstFolder = destDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: dstFolder, withIntermediateDirectories: true)
        _ = try createFile(named: "keep.txt", in: dstFolder, content: "important")
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.copy(urls: [srcFile], to: destDir, conflictResolver: resolver)
            XCTFail("File-onto-folder overwrite must fail because of the folder protection")
        } catch is FileOperationBatchError {
            // expected
        }
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dstFolder.path, isDirectory: &isDir)
                      && isDir.boolValue, "destination must have stayed a folder")
        XCTAssertEqual(try String(contentsOf: dstFolder.appendingPathComponent("keep.txt"), encoding: .utf8),
                       "important", "Folder contents must be untouched")
    }

    func test_MergeCopy_NestedKindMismatch_FailsOnlyThatChild_RestMerged() async throws {
        // In the source "sub" is a FILE, in the destination a FOLDER with
        // content → that child fails (folder protection), the sibling file
        // still merges; the protected folder keeps its content.
        let srcProj = sourceDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: srcProj, withIntermediateDirectories: true)
        try "flat".write(to: srcProj.appendingPathComponent("sub"),
                         atomically: true, encoding: .utf8)
        try "ok".write(to: srcProj.appendingPathComponent("ok.txt"),
                       atomically: true, encoding: .utf8)

        let dstProj = destDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(
            at: dstProj.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "protected".write(to: dstProj.appendingPathComponent("sub/content.txt"),
                              atomically: true, encoding: .utf8)

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.copy(urls: [srcProj], to: destDir, conflictResolver: resolver)
            XCTFail("a kind mismatch (file↔folder) must be reported as a batch error")
        } catch is FileOperationBatchError {
            // expected
        }
        // Protected: the destination folder "sub" including content is intact.
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("sub/content.txt"), encoding: .utf8),
                       "protected")
        // The rest of the merge still went through.
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("ok.txt"), encoding: .utf8), "ok")
    }

    func test_MoveURLs_Overwrite_Directory_MergesAndRemovesDrainedSource() async throws {
        // Move variant of the merge: same-named file replaced, destination-only
        // file preserved, new subfolder added — and the drained source folder
        // is gone afterwards.
        let srcProj = sourceDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(
            at: srcProj.appendingPathComponent("fresh"), withIntermediateDirectories: true)
        try "same-new".write(to: srcProj.appendingPathComponent("same.txt"),
                             atomically: true, encoding: .utf8)
        try "new".write(to: srcProj.appendingPathComponent("fresh/new.txt"),
                        atomically: true, encoding: .utf8)

        let dstProj = destDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: dstProj, withIntermediateDirectories: true)
        try "same-old".write(to: dstProj.appendingPathComponent("same.txt"),
                             atomically: true, encoding: .utf8)
        try "target-only".write(to: dstProj.appendingPathComponent("only_dst.txt"),
                                atomically: true, encoding: .utf8)

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        let count = try await service.move(urls: [srcProj], to: destDir, conflictResolver: resolver)

        XCTAssertEqual(count, 1)
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("same.txt"), encoding: .utf8),
                       "same-new", "same-named file must be replaced by the source version")
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("only_dst.txt"), encoding: .utf8),
                       "target-only", "a destination-only file must be preserved")
        XCTAssertEqual(try String(contentsOf: dstProj.appendingPathComponent("fresh/new.txt"), encoding: .utf8),
                       "new", "New subfolder must have been carried over")
        XCTAssertFalse(FileManager.default.fileExists(atPath: srcProj.path),
                       "the emptied source folder must be removed after the merge move")
    }

    func test_CopyItems_Overwrite_SameDirectory_ThrowsIdenticalBeforeCopy() async throws {
        // Source and target folder are the same (both panels on one folder). This
        // must fail as a batch error and leave the original untouched.
        let proj = sourceDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try "important".write(to: proj.appendingPathComponent("keep.txt"),
                              atomically: true, encoding: .utf8)

        let item = FileItem(
            id: proj.path, url: proj, name: "Project",
            displayName: "Project", kind: .directory,
            size: nil, modificationDate: nil, typeDescription: "",
            isHidden: false, isDirectoryLike: true
        )
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            // Target == source directory (sourceDir).
            _ = try await service.copy(items: [item], to: sourceDir, conflictResolver: resolver)
            XCTFail("Copying into the same folder must fail")
        } catch is FileOperationBatchError {
            // expected
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: proj.appendingPathComponent("keep.txt").path),
            "the source folder's content must not be touched when the destination is identical")
    }

    func test_CopyItems_FolderIntoOwnSubdirectory_Rejected() async throws {
        // Copying a folder into its own subfolder must
        // be rejected — otherwise performCopy recurses into the just-
        // created destination subtree (growing endlessly → disk full).
        let tree = sourceDir.appendingPathComponent("Tree")
        let sub = tree.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "x".write(to: tree.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

        let item = FileItem(
            id: tree.path, url: tree, name: "Tree", displayName: "Tree",
            kind: .directory, size: nil, modificationDate: nil,
            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.copy(items: [item], to: sub, conflictResolver: resolver)
            XCTFail("Copying a folder into its own subfolder must fail")
        } catch is FileOperationBatchError {
            // expected
        }
        // No temp/junk tree created in the destination subfolder.
        let subContents = try FileManager.default.contentsOfDirectory(atPath: sub.path)
        XCTAssertTrue(subContents.isEmpty, "nothing may have been created in the destination subfolder")
    }

    func test_CopyURL_SameFileSameDirectory_SkippedNotError() async throws {
        // Copy a file onto itself (destination == source folder,
        // same name) → clean skip (count 0), NO error, original intact.
        let src = try createFile(named: "self.txt", in: sourceDir, content: "data")

        let count = try await service.copy(urls: [src], to: sourceDir)

        XCTAssertEqual(count, 0, "File onto itself → skip, not counted as a success")
        XCTAssertEqual(try String(contentsOf: src, encoding: .utf8), "data",
                       "the original file must stay untouched")
        let names = try FileManager.default.contentsOfDirectory(atPath: sourceDir.path)
        XCTAssertEqual(names, ["self.txt"], "Only the original file may be present (no temp junk)")
    }

    func test_CopyURL_DirectoryIntoOwnSubdirectory_Throws() async throws {
        // Copying a folder via copy(urls:) (drag&drop/paste)
        // into its OWN subfolder must be rejected — otherwise
        // performCopy recurses into the growing destination subtree (disk full).
        let parent = sourceDir.appendingPathComponent("parent")
        let sub = parent.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        _ = try createFile(named: "f.txt", in: parent)

        do {
            _ = try await service.copy(urls: [parent], to: sub)
            XCTFail("copying a folder into its own subfolder must throw")
        } catch {
            // expected (FileOperationError or FileOperationBatchError)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sub.appendingPathComponent("parent").path),
            "NO recursive self-copy may be created in the subfolder"
        )
    }

    func test_TemporarySiblingName_RespectsNameMax() {
        // Temp sibling name must not exceed NAME_MAX (255 bytes).
        let longName = String(repeating: "é", count: 300)   // 300 characters = 600 UTF-8 bytes
        let temp = FileOperationService.temporarySiblingName(for: longName)
        XCTAssertLessThanOrEqual(temp.utf8.count, 255, "Temp name must stay <= NAME_MAX")
        XCTAssertTrue(temp.hasPrefix(".sudocommander-inprogress-"))
        guard let dash = temp.lastIndex(of: "-") else { return XCTFail("no separator in \(temp)") }
        let kept = temp[temp.index(after: dash)...]
        XCTAssertFalse(kept.isEmpty)
        XCTAssertTrue(kept.allSatisfy { $0 == "é" }, "no character is cut in half")
        // A short name is kept in full.
        let shortTemp = FileOperationService.temporarySiblingName(for: "short.txt")
        XCTAssertTrue(shortTemp.hasSuffix("-short.txt"), "a short name must be appended unchanged")
    }

    func test_CopyURL_Resolver_Overwrite_CopyFailure_KeepsExistingDestination() async throws {
        // Regression: on "overwrite", the
        // old destination may be removed ONLY after a successful copy. If the
        // copy fails (here: non-existent source), the original must
        // remain untouched — otherwise data loss, especially on volumes without
        // a Trash, where removal is permanent.
        let missingSrc = sourceDir.appendingPathComponent("ghost.txt")   // does NOT exist
        let dst = try createFile(named: "ghost.txt", in: destDir, content: "IMPORTANT")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.copy(urls: [missingSrc], to: destDir, conflictResolver: resolver)
            XCTFail("Copying a non-existent source must fail")
        } catch is FileOperationBatchError {
            // expected — a partial failure is reported as a batch error.
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path),
                      "the old destination must survive a failed overwrite")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "IMPORTANT",
                       "Content of the old destination must be untouched")
    }

    func test_CopyURL_Resolver_Skip_LeavesExistingDestinationUntouched() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        let dst = try createFile(named: "doc.txt", in: destDir, content: "old")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        }

        let count = try await service.copy(urls: [src], to: destDir, conflictResolver: resolver)

        XCTAssertEqual(count, 0, "a skip must not be counted as a success")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "old",
                       "Destination file must stay unchanged")
        // NO counter-suffix file created.
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("doc 2.txt").path))
    }

    func test_CopyURL_Resolver_Rename_AppendsCounterAndKeepsBoth() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        let dst = try createFile(named: "doc.txt", in: destDir, content: "old")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .rename, applyToAll: false)
        }

        _ = try await service.copy(urls: [src], to: destDir, conflictResolver: resolver)

        let renamed = destDir.appendingPathComponent("doc 2.txt")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "new")
    }

    func test_CopyURL_Resolver_Cancel_ThrowsCancellationError() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        _ = try createFile(named: "doc.txt", in: destDir, content: "old")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            nil   // = user clicks Cancel
        }

        do {
            _ = try await service.copy(urls: [src], to: destDir, conflictResolver: resolver)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(type(of: error))")
        }
    }

    func test_CopyURL_Resolver_ApplyToAll_OnlyCalledOnceAcrossBatch() async throws {
        // 3 conflicts; the resolver is asked on the first, after that
        // the batchPolicy locks and the resolver must NOT be called again.
        let s1 = try createFile(named: "a.txt", in: sourceDir, content: "src1")
        let s2 = try createFile(named: "b.txt", in: sourceDir, content: "src2")
        let s3 = try createFile(named: "c.txt", in: sourceDir, content: "src3")
        _ = try createFile(named: "a.txt", in: destDir, content: "dst1")
        _ = try createFile(named: "b.txt", in: destDir, content: "dst2")
        _ = try createFile(named: "c.txt", in: destDir, content: "dst3")

        let callCount = ResolverCallCounter()

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            await callCount.increment()
            return FileOperationConflictDecision(resolution: .overwrite, applyToAll: true)
        }

        _ = try await service.copy(urls: [s1, s2, s3], to: destDir, conflictResolver: resolver)

        let observed = await callCount.value
        XCTAssertEqual(observed, 1, "applyToAll must lock in after the first conflict")

        // All 3 targets were actually overwritten.
        XCTAssertEqual(try String(contentsOf: destDir.appendingPathComponent("a.txt"), encoding: .utf8), "src1")
        XCTAssertEqual(try String(contentsOf: destDir.appendingPathComponent("b.txt"), encoding: .utf8), "src2")
        XCTAssertEqual(try String(contentsOf: destDir.appendingPathComponent("c.txt"), encoding: .utf8), "src3")
    }

    func test_CopyURL_NilResolver_FallsBackToRename_BackwardsCompatible() async throws {
        // Safety test: without a supplied resolver, the old
        // default behavior (counter suffix) must be preserved.
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        let dst = try createFile(named: "doc.txt", in: destDir, content: "old")

        _ = try await service.copy(urls: [src], to: destDir)

        let renamed = destDir.appendingPathComponent("doc 2.txt")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "new")
    }

    func test_MoveURL_Resolver_Overwrite_ReplacesExistingDestination() async throws {
        let src = try createFile(named: "doc.txt", in: sourceDir, content: "new")
        _ = try createFile(named: "doc.txt", in: destDir, content: "old")

        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        _ = try await service.move(urls: [src], to: destDir, conflictResolver: resolver)

        // Source is gone (move), target has new content.
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path))
        let dst = destDir.appendingPathComponent("doc.txt")
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "new")
    }

    func test_MoveURL_Overwrite_MissingSourceKeepsExistingDestination() async throws {
        let missingSource = sourceDir.appendingPathComponent("doc.txt")
        let destination = try createFile(named: "doc.txt", in: destDir, content: "important")
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.move(
                urls: [missingSource],
                to: destDir,
                conflictResolver: resolver
            )
            XCTFail("A missing source must be reported as a batch error")
        } catch is FileOperationBatchError {
            // expected
        }

        XCTAssertEqual(
            try String(contentsOf: destination, encoding: .utf8),
            "important",
            "the existing destination must not be removed before a failed move"
        )
    }

    func test_MoveURL_DirectoryIntoOwnSubdirectoryRejectedWithoutTouchingNestedTarget() async throws {
        let tree = sourceDir.appendingPathComponent("Tree")
        let subdirectory = tree.appendingPathComponent("sub")
        let nestedTarget = subdirectory.appendingPathComponent("Tree")
        try FileManager.default.createDirectory(at: nestedTarget, withIntermediateDirectories: true)
        let marker = try createFile(named: "keep.txt", in: nestedTarget, content: "kept")
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            XCTFail("No conflict dialog may be shown on self-nesting")
            return FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            _ = try await service.move(
                urls: [tree],
                to: subdirectory,
                conflictResolver: resolver
            )
            XCTFail("a folder must not be moved into its own subfolder")
        } catch is FileOperationBatchError {
            // expected
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "kept")
    }
}

/// Actor for the resolver-call counter — we need a Sendable
/// container, because the resolver is `@Sendable` and may not directly
/// capture a `var counter: Int`.
actor ResolverCallCounter {
    private(set) var value: Int = 0
    func increment() { value += 1 }
}

/// MainActor-isolated collector for the progress events. Avoids the
/// need for `XCTestExpectation` and satisfies the callback's `@MainActor`
/// constraint without further `async` hops.
@MainActor
final class ProgressCollector {
    var events: [OperationProgress] = []
}

/// Tests for `ShellScriptLauncher` — detection of executable .sh files
/// (double-click → Terminal) and the shell quoting.
final class ShellScriptLauncherTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    private func writeFile(_ name: String, executable: Bool) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\necho hi\n".write(to: url, atomically: true, encoding: .utf8)
        if executable {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
        } else {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
        }
        return url
    }

    func test_ExecutableSh_IsRecognized() throws {
        let url = try writeFile("script.sh", executable: true)
        XCTAssertTrue(ShellScriptLauncher.isExecutableShellScript(url))
    }

    func test_NonExecutableSh_IsNotRecognized() throws {
        let url = try writeFile("script.sh", executable: false)
        XCTAssertFalse(ShellScriptLauncher.isExecutableShellScript(url),
                       "Only the executable bit makes a .sh double-click launchable")
    }

    func test_ExecutableNonSh_IsNotRecognized() throws {
        let url = try writeFile("tool", executable: true)   // executable, but not a .sh
        XCTAssertFalse(ShellScriptLauncher.isExecutableShellScript(url))
    }

    func test_DirectoryNamedDotSh_IsNotRecognized() throws {
        let folder = dir.appendingPathComponent("bundle.sh")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(ShellScriptLauncher.isExecutableShellScript(folder),
                       "a folder named „…\u{200B}.sh\" must not count as a script")
    }

    func test_UpperCaseExtension_IsRecognized() throws {
        let url = try writeFile("Backup.SH", executable: true)
        XCTAssertTrue(ShellScriptLauncher.isExecutableShellScript(url))
    }

    func test_ShellQuote_EscapesSpacesQuotesBackslashes() {
        XCTAssertEqual(ShellScriptLauncher.shellQuote("/tmp/a b"), "'/tmp/a b'")
        // Single quote → '\'' sequence.
        XCTAssertEqual(ShellScriptLauncher.shellQuote("it's"), "'it'\\''s'")
        // Backslashes/double-quotes stay literal inside single quotes.
        XCTAssertEqual(ShellScriptLauncher.shellQuote(#"a\"b"#), #"'a\"b'"#)
    }
}


/// Regression tests for file operations: backup-swap on overwrite, archive cleanup ownership,
/// containment guard in the exact-destination copy preflights.
final class FileOperationEdgeCaseTests: XCTestCase {

    private func tempDir(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: Backup-swap (promoteReplacingExisting)

    func test_Promote_ReplacesExisting_NewContentAtDestination() throws {
        let dir = try tempDir("promote")
        let dst = dir.appendingPathComponent("file.txt")
        let temp = dir.appendingPathComponent(".tmp-file.txt")
        try Data("old".utf8).write(to: dst)
        try Data("new".utf8).write(to: temp)

        try FileOperationService().promoteReplacingExisting(temp: temp, to: dst)

        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    }

    /// The core of the backup-swap doctrine: if promotion fails, the OLD
    /// version must be restored — never a destination with neither version.
    /// Promotion is forced to fail by handing over a temp path that does
    /// not exist (the old delete-then-move order would have deleted the
    /// destination before noticing).
    func test_Promote_FailedPromotion_RestoresOldVersion() throws {
        let dir = try tempDir("promote-fail")
        let dst = dir.appendingPathComponent("file.txt")
        let missingTemp = dir.appendingPathComponent(".tmp-missing")
        try Data("old".utf8).write(to: dst)

        XCTAssertThrowsError(
            try FileOperationService().promoteReplacingExisting(temp: missingTemp, to: dst))

        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "old",
                       "the old version must be restored after a failed promote")
    }

    // MARK: Archive cleanup ownership

    func test_Extract_IntoExistingFolder_ThrowsAndKeepsFolder() async throws {
        let dir = try tempDir("extract-exists")
        // Build a tiny zip so that extract gets as far as the mkdir.
        let payload = dir.appendingPathComponent("payload.txt")
        try Data("x".utf8).write(to: payload)
        let zip = dir.appendingPathComponent("a.zip")
        try await ArchiveService.pack(items: [payload], to: zip)

        let dest = dir.appendingPathComponent("dest")
        let keepsake = dest.appendingPathComponent("precious.txt")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: keepsake)

        do {
            try await ArchiveService.extract(archive: zip, to: dest)
            XCTFail("extract into an existing folder must fail")
        } catch {
            // expected
        }
        XCTAssertEqual(try String(contentsOf: keepsake, encoding: .utf8), "precious",
                       "the pre-existing folder must not be touched")
    }

    func test_Pack_OntoExistingArchive_ThrowsAndKeepsArchive() async throws {
        let dir = try tempDir("pack-exists")
        let payload = dir.appendingPathComponent("payload.txt")
        try Data("x".utf8).write(to: payload)
        let zip = dir.appendingPathComponent("a.zip")
        try Data("i am not a zip but i am precious".utf8).write(to: zip)

        do {
            try await ArchiveService.pack(items: [payload], to: zip)
            XCTFail("pack onto an existing archive must fail")
        } catch {
            // expected
        }
        XCTAssertEqual(try String(contentsOf: zip, encoding: .utf8),
                       "i am not a zip but i am precious",
                       "the pre-existing archive must not be deleted or changed")
    }

    // MARK: Containment guard (exact-destination copy)

    func test_CopyToExactDestination_InsideItself_IsRejected() async throws {
        let dir = try tempDir("containment")
        let src = dir.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)

        do {
            _ = try await FileOperationService().copy(
                url: src, toExactDestination: src.appendingPathComponent("backup"))
            XCTFail("copying a folder into itself must be rejected")
        } catch {
            // Language-independent: the catalog text of the containment error in
            // the active UI language (the test host may run in any language).
            let expected = String(localized: "A folder cannot be copied into itself")
            XCTAssertTrue(error.localizedDescription.contains(expected),
                          "the error message should name the copy-into-itself case: \(error.localizedDescription)")
        }
    }
}


/// Copying a git repo folder to an SSD failed
/// entirely ("Succeeded: 0") because `.git/fsmonitor--daemon.ipc` is a Unix
/// socket. Special files cannot be copied; they must be skipped and
/// reported, not fail the whole top-level item.
final class SpecialFileSkipTests: XCTestCase {
    func test_CopyFolderWithFIFO_SucceedsAndReportsSkip() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("special-\(UUID().uuidString)")
        let src = base.appendingPathComponent("repo", isDirectory: true)
        let git = src.appendingPathComponent(".git", isDirectory: true)
        let dst = base.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try Data("x".utf8).write(to: src.appendingPathComponent("README.md"))
        // A FIFO takes the same "special file" path as a socket — and is
        // trivial to create.
        XCTAssertEqual(mkfifo(git.appendingPathComponent("fsmonitor--daemon.ipc").path, 0o600), 0)

        let service = FileOperationService()
        let item = FileItem(id: src.path, url: src, name: "repo", displayName: "repo",
                            kind: .directory, size: nil, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let count = try await service.copy(items: [item], to: dst)

        XCTAssertEqual(count, 1, "the folder must be copied despite the socket/FIFO")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("repo/README.md"), encoding: .utf8), "x")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("repo/.git/fsmonitor--daemon.ipc").path))
        XCTAssertEqual(service.skippedSpecialFiles, ["repo/.git/fsmonitor--daemon.ipc"])
    }

    /// The real thing: a bound Unix-domain socket (what git's fsmonitor
    /// daemon leaves in `.git/`).
    func test_CopyFolderWithUnixSocket_SucceedsAndReportsSkip() async throws {
        // Short path on purpose: sun_path holds 104 bytes, the default
        // temporaryDirectory (/var/folders/…/T/) + UUID would exceed it.
        let base = URL(fileURLWithPath: "/tmp/sk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let src = base.appendingPathComponent("repo", isDirectory: true)
        let dst = base.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try Data("x".utf8).write(to: src.appendingPathComponent("file.txt"))

        let sockPath = src.appendingPathComponent("daemon.ipc").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8CString)
        try XCTSkipUnless(pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path), "temp path too long for sun_path")
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bindResult, 0, "bind failed: \(String(cString: strerror(errno)))")
        defer { close(fd) }

        let service = FileOperationService()
        let item = FileItem(id: src.path, url: src, name: "repo", displayName: "repo",
                            kind: .directory, size: nil, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let count = try await service.copy(items: [item], to: dst)

        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("repo/file.txt").path))
        XCTAssertEqual(service.skippedSpecialFiles, ["repo/daemon.ipc"])
    }
}

/// Compound extensions and dangling links at the destination. "test.tar.bz2" must
/// duplicate to "test copy.tar.bz2", not "test.tar copy.bz2". A dangling symbolic link
/// in the destination is a conflict. `fileExists` follows links and missed it, so
/// moving the copy into place failed ("already an item with the same name"), and
/// "Skip" had nothing to skip.
final class CompoundExtensionAndLinkConflictTests: XCTestCase {
    private var directory: URL!
    private let service = FileOperationService()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("link-conflict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func test_StemAndExtension_KeepsCompoundArchiveExtensions() {
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "test.tar.bz2").stem, "test")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "test.tar.bz2").ext, "tar.bz2")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "Backup.TAR.GZ").ext, "TAR.GZ", "case is kept, matching is not")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "notes.txt").stem, "notes")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "notes.txt").ext, "txt")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "README").ext, "")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "README").stem, "README")
        XCTAssertEqual(FileOperationService.stemAndExtension(of: "tar.gz").stem, "tar", "a name that is only an extension keeps a stem")
    }

    func test_DuplicateURL_CompoundExtension_InsertsTheSuffixBeforeIt() throws {
        let source = directory.appendingPathComponent("test.tar.bz2")
        try Data("x".utf8).write(to: source)
        let suffix = String(localized: "copy")
        XCTAssertEqual(try service.nonConflictingDuplicateURL(for: source).lastPathComponent, "test \(suffix).tar.bz2")
        try Data("x".utf8).write(to: directory.appendingPathComponent("test \(suffix).tar.bz2"))
        XCTAssertEqual(try service.nonConflictingDuplicateURL(for: source).lastPathComponent, "test \(suffix) 2.tar.bz2")
        XCTAssertEqual(try service.nonConflictingURL(for: source).lastPathComponent, "test 2.tar.bz2")
    }

    func test_ItemExists_SeesADanglingSymbolicLink() throws {
        let link = directory.appendingPathComponent("broken")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/nonexistent/target"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path), "the premise: fileExists follows the link")
        XCTAssertTrue(service.itemExists(at: link))
        XCTAssertFalse(service.itemExists(at: directory.appendingPathComponent("missing")))
    }

    func test_Copy_OverADanglingLinkInTheDestination_SkipsOrOverwrites() async throws {
        let source = directory.appendingPathComponent("src", isDirectory: true)
        let destination = directory.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("broken_link")
        try Data("payload".utf8).write(to: file)
        let stale = destination.appendingPathComponent("broken_link")
        try FileManager.default.createSymbolicLink(at: stale, withDestinationURL: URL(fileURLWithPath: "/nonexistent/target"))

        // Skip: the dead link stays, nothing fails.
        let skip: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        }
        let skipped = try await service.copy(urls: [file], to: destination, conflictResolver: skip)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: stale.path), "/nonexistent/target")

        // Overwrite: the file replaces the dead link, no staging leftovers.
        let overwrite: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }
        let copied = try await service.copy(urls: [file], to: destination, conflictResolver: overwrite)
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(try Data(contentsOf: stale), Data("payload".utf8))
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: stale.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: destination.path)
            .contains { $0.hasPrefix(FileOperationService.stagingNamePrefix) })
    }
}
