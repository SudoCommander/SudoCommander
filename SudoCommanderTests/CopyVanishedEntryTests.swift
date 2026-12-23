import Darwin
import XCTest
@testable import SudoCommander

/// Lists one extra, non-existent entry in the folder with the given name — like a
/// file another program deletes after the folder was listed.
private final class PhantomListingFileManager: FileManager {
    private let folderName: String
    private let phantomName: String

    init(folderName: String, phantomName: String) {
        self.folderName = folderName
        self.phantomName = phantomName
        super.init()
    }

    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        var contents = try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        if url.lastPathComponent == folderName {
            contents.append(url.appendingPathComponent(phantomName))
        }
        return contents
    }
}

/// Entries that vanish after their folder was listed. A copy or a merge skips and
/// names them. A strict copy (cross-volume move) still fails, and so does a
/// missing top-level source.
/// Regression: copying a project folder while a test run rewrote its `.xcresult`
/// data failed the whole folder ("… data.0~… doesn't exist").
final class CopyVanishedEntryTests: XCTestCase {

    private var root: URL!
    private let phantom = "data.0~phantom=="

    private var project: URL { root.appendingPathComponent("src/Proj") }
    private var destination: URL { root.appendingPathComponent("dest") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CopyVanishedEntry-\(UUID().uuidString)")
        let sub = project.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: project.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: sub.appendingPathComponent("b.txt"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: destination.appendingPathComponent(relativePath).path)
    }

    func test_FolderCopy_SkipsAnEntryThatVanishedAfterListing() async throws {
        let service = FileOperationService(
            fileManager: PhantomListingFileManager(folderName: "sub", phantomName: phantom))

        let copied = try await service.copy(urls: [project], to: destination)

        XCTAssertEqual(copied, 1, "the folder counts as copied")
        XCTAssertTrue(exists("Proj/a.txt"))
        XCTAssertTrue(exists("Proj/sub/b.txt"))
        XCTAssertFalse(exists("Proj/sub/\(phantom)"))
        XCTAssertEqual(service.vanishedFiles, ["Proj/sub/\(phantom)"])
        XCTAssertEqual(service.skippedEntryNotes.count, 1, "the status line names the skipped entry")
    }

    /// Cross-volume moves copy strictly: deleting the source afterwards must not
    /// lose a file that was only renamed while the folder was copied.
    func test_StrictCopy_VanishedEntryStillFails() async throws {
        let service = FileOperationService(
            fileManager: PhantomListingFileManager(folderName: "sub", phantomName: phantom))
        do {
            _ = try await service.performCopy(
                from: project, to: destination.appendingPathComponent("strict"),
                relativeDisplayPath: "Proj", skippingUncopyableEntries: false,
                perFileProgress: { _, _ in })
            XCTFail("a vanished entry must fail the strict copy")
        } catch {
            XCTAssertTrue(FileOperationService.isNoSuchFileError(error), "\(error)")
        }
        XCTAssertTrue(service.vanishedFiles.isEmpty)
    }

    func test_MergeCopy_SkipsAnEntryThatVanishedAfterListing() async throws {
        let service = FileOperationService(
            fileManager: PhantomListingFileManager(folderName: "Proj", phantomName: phantom))
        let existing = destination.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        let merged = try await service.mergeCopy(
            from: project, into: existing, relativeDisplayPath: "Proj", perFileProgress: { _, _ in })

        XCTAssertEqual(merged.failures, [])
        XCTAssertEqual(service.vanishedFiles, ["Proj/\(phantom)"])
        XCTAssertTrue(exists("Proj/a.txt"))
        XCTAssertTrue(exists("Proj/sub/b.txt"))
    }

    /// A selected or pasted item that does not exist is a failure, not a skip.
    func test_MissingTopLevelSource_FailsAndSaysFailed() async throws {
        let service = FileOperationService()
        do {
            _ = try await service.copy(urls: [root.appendingPathComponent("src/\(phantom)")], to: destination)
            XCTFail("a missing source must fail")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 0)
            XCTAssertTrue(service.vanishedFiles.isEmpty)
            let failures = error.failures.joined(separator: "\n")
            XCTAssertEqual(error.errorDescription, String(localized: "\(error.action) failed.\n\(failures)\("")"))
        }
    }

    func test_BatchError_SaysPartiallyOnlyWhenSomethingSucceeded() {
        let none = FileOperationBatchError(action: "Copy", succeededCount: 0, failures: ["X: gone"])
        let some = FileOperationBatchError(action: "Copy", succeededCount: 2, failures: ["X: gone"])

        XCTAssertEqual(none.errorDescription, String(localized: "\("Copy") failed.\n\("X: gone")\("")"))
        XCTAssertEqual(some.errorDescription, String(localized:
            "\("Copy") partially failed. Succeeded: \(2), failed: \(1).\n\("X: gone")\("")"))
        XCTAssertNotEqual(none.errorDescription, some.errorDescription)
    }
}

/// Protected entries in the copy engine: Finder locks (UF_IMMUTABLE, "Locked" in
/// Get Info), read-only folders and ACLs that deny deleting. `copyfile` copies the
/// lock onto the staged copy, and its publishing rename then failed with EPERM.
/// So every copy of a locked item failed and left a hidden
/// `.sudocommander-inprogress-*` entry. A staged tree with a read-only (0555)
/// folder could not be removed after a failure or a cancel either:
/// `removeItem` neither unlocks nor chmods.
final class LockedEntryCopyTests: XCTestCase {
    private var root: URL!
    private var source: URL { root.appendingPathComponent("src") }
    private var destination: URL { root.appendingPathComponent("dst") }
    private let lockFlag = UInt32(UF_IMMUTABLE)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LockedEntryCopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Locked, read-only and ACL-protected fixtures cannot be removed as they are.
        Self.unlock(root)
        _ = Self.run("/bin/chmod", ["-R", "-N", root.path])
        try FileManager.default.removeItem(at: root)
    }

    /// Clears every flag and makes folders writable again, without following links.
    private static func unlock(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        _ = lchflags(url.path, 0)
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return }
        _ = chmod(url.path, 0o755)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
            unlock(url.appendingPathComponent(name))
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func lock(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(chflags(url.path, lockFlag), 0, "the fixture is locked", file: file, line: line)
    }

    private func isLocked(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & lockFlag != 0
    }

    private func stagingEntries(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(".sudocommander-inprogress-") }
    }

    private let merge: FileOperationService.ConflictResolver = { _, _ in
        FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
    }

    /// A rename seam under which publishing `failingName` fails (as on a full or
    /// vanished volume); every other rename is real.
    private static func failingPublication(of failingName: String,
                                           with failure: Error = POSIXFileSystemError(code: EIO, message: "injected"))
        -> FileOperationService.EntryRenamer {
        { item, parent, name, replacing in
            if name == failingName { throw failure }
            try POSIXFileSystem.rename(item, toParent: parent, name: name, replacing: replacing)
        }
    }

    /// `parent/T` holding `ro/a.txt` with `ro` read-only (0555), and a locked sibling `z.txt`.
    private func makeTreeWithReadOnlyFolder(in parent: URL) throws -> URL {
        let tree = parent.appendingPathComponent("T")
        let readOnly = tree.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: readOnly.appendingPathComponent("a.txt"))
        try Data("z".utf8).write(to: tree.appendingPathComponent("z.txt"))
        lock(tree.appendingPathComponent("z.txt"))
        XCTAssertEqual(chmod(readOnly.path, 0o555), 0)
        return tree
    }

    // MARK: - Locked items are published with their lock

    func test_Copy_LockedFile_SucceedsAndKeepsTheLock() async throws {
        let file = source.appendingPathComponent("locked.txt")
        try Data("payload".utf8).write(to: file)
        lock(file)
        for allowClone in [true, false] {   // the clone and the chunked copy both keep the lock
            let target = destination.appendingPathComponent(allowClone ? "clone" : "chunked")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let service = FileOperationService()
            service.allowCloneFastPath = allowClone

            let copied = try await service.copy(urls: [file], to: target)

            XCTAssertEqual(copied, 1)
            let copy = target.appendingPathComponent("locked.txt")
            XCTAssertEqual(try Data(contentsOf: copy), Data("payload".utf8))
            XCTAssertTrue(isLocked(copy), "the copy stays locked, as in the Finder")
            XCTAssertEqual(stagingEntries(in: target), [])
        }
        XCTAssertTrue(isLocked(file))
    }

    func test_Copy_LockedFolder_SucceedsAndKeepsTheLock() async throws {
        let folder = source.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("inner".utf8).write(to: folder.appendingPathComponent("inner.txt"))
        lock(folder)

        let copied = try await FileOperationService().copy(urls: [folder], to: destination)

        XCTAssertEqual(copied, 1)
        let copy = destination.appendingPathComponent("Locked")
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("inner.txt")), Data("inner".utf8))
        XCTAssertTrue(isLocked(copy))
        XCTAssertEqual(stagingEntries(in: destination), [])
    }

    /// A merge publishes each file on its own, so each locked file used to fail.
    func test_MergeCopy_LockedFiles_AreAddedAndReplacedWithTheirLock() async throws {
        let project = source.appendingPathComponent("Project")
        let existing = destination.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("added".utf8).write(to: project.appendingPathComponent("added.txt"))
        try Data("replacement".utf8).write(to: project.appendingPathComponent("replaced.txt"))
        try Data("old".utf8).write(to: existing.appendingPathComponent("replaced.txt"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)],
                                              ofItemAtPath: existing.appendingPathComponent("replaced.txt").path)
        lock(project.appendingPathComponent("added.txt"))
        lock(project.appendingPathComponent("replaced.txt"))

        let copied = try await FileOperationService().copy(urls: [project], to: destination, conflictResolver: merge)

        XCTAssertEqual(copied, 1)
        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("added.txt")), Data("added".utf8))
        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("replaced.txt")), Data("replacement".utf8))
        XCTAssertTrue(isLocked(existing.appendingPathComponent("added.txt")))
        XCTAssertTrue(isLocked(existing.appendingPathComponent("replaced.txt")))
        XCTAssertEqual(stagingEntries(in: existing), [])
    }

    /// The copy is published locked; removing the locked source then fails and
    /// is reported — the source itself is never unlocked.
    func test_Move_AcrossVolumes_LockedFile_PublishesLockedCopyAndKeepsTheSource() async throws {
        let file = source.appendingPathComponent("locked.txt")
        try Data("payload".utf8).write(to: file)
        lock(file)
        let service = FileOperationService(volumeComparison: { _, _ in false })

        do {
            _ = try await service.move(urls: [file], to: destination)
            XCTFail("a locked source cannot be removed after the copy")
        } catch let error as FileOperationBatchError {
            let copy = destination.appendingPathComponent("locked.txt")
            XCTAssertTrue(error.localizedDescription.contains(copy.path), "names the kept copy: \(error.localizedDescription)")
        }

        let copy = destination.appendingPathComponent("locked.txt")
        XCTAssertEqual(try Data(contentsOf: copy), Data("payload".utf8))
        XCTAssertTrue(isLocked(copy))
        XCTAssertTrue(isLocked(file), "the source stays, still locked")
        XCTAssertEqual(stagingEntries(in: destination), [])
    }

    /// If the lock cannot be put back on the published copy, the copy is kept
    /// and the status names it. Modelled through the rename seam: the published
    /// entry is renamed away before its lock is restored.
    func test_Copy_LockCannotBeRestored_KeepsTheCopyAndNamesIt() async throws {
        let file = source.appendingPathComponent("locked.txt")
        try Data("payload".utf8).write(to: file)
        lock(file)
        let service = FileOperationService(renameEntry: { item, parent, name, replacing in
            try POSIXFileSystem.rename(item, toParent: parent, name: name, replacing: replacing)
            if name == "locked.txt" {
                try POSIXFileSystem.rename(parent.appendingPathComponent(name), toParent: parent, name: "moved away.txt")
            }
        })

        let copied = try await service.copy(urls: [file], to: destination)

        XCTAssertEqual(copied, 1, "the copy itself succeeded")
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("moved away.txt")), Data("payload".utf8))
        let published = destination.appendingPathComponent("locked.txt").path
        XCTAssertEqual(service.skippedEntryNotes,
                       [String(localized: "The protection of \(1) item(s) could not be restored: \(published)")])
    }

    /// A staged copy that cannot even be checked is named in the warnings. Here its
    /// folder loses the search permission. Such a copy used to count as removed.
    func test_Copy_StagedCopyThatCannotBeChecked_IsNamedInTheWarnings() async throws {
        let file = source.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let destinationFolder = destination
        let service = FileOperationService(renameEntry: { item, parent, name, replacing in
            if name == "a.txt" {
                _ = chmod(destinationFolder.path, 0o600)
                throw POSIXFileSystemError(code: EIO, message: "injected")
            }
            try POSIXFileSystem.rename(item, toParent: parent, name: name, replacing: replacing)
        })
        defer { _ = chmod(destinationFolder.path, 0o755) }

        do {
            _ = try await service.copy(urls: [file], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertTrue(error.warnings.contains { $0.contains(FileOperationService.stagingNamePrefix) },
                          "the staged copy is named: \(error.warnings)")
        }
    }

    // MARK: - Folders protected by an ACL (~/Documents, ~/Desktop, ~/Downloads)

    /// The extended ACL of the entry itself, as text ("" when it has none).
    private func aclText(_ url: URL) -> String {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return "" }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return "" }
        defer { acl_free(UnsafeMutableRawPointer(text)) }
        return String(cString: text)
    }

    /// A folder with the ACL macOS puts on ~/Documents, ~/Desktop and ~/Downloads.
    private func makeDenyDeleteFolder(named name: String) throws -> URL {
        let folder = source.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("inner".utf8).write(to: folder.appendingPathComponent("inner.txt"))
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:everyone deny delete", folder.path]), 0)
        XCTAssertTrue(aclText(folder).contains("deny"), "the fixture carries the ACL")
        return folder
    }

    /// `copyfile` copies the ACL. "everyone deny delete" made renaming the staged
    /// copy fail with EACCES, so the first copy of ~/Documents onto a backup drive
    /// failed every time.
    func test_Copy_FolderWithDenyDeleteACL_SucceedsAndKeepsTheACL() async throws {
        let folder = try makeDenyDeleteFolder(named: "Documents")

        let copied = try await FileOperationService().copy(urls: [folder], to: destination)

        XCTAssertEqual(copied, 1)
        let copy = destination.appendingPathComponent("Documents")
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("inner.txt")), Data("inner".utf8))
        XCTAssertTrue(aclText(copy).contains("deny"), "the copy keeps the ACL, as in the Finder")
        XCTAssertEqual(stagingEntries(in: destination), [])
    }

    /// Only the delete denials are lifted. A staged copy that stays behind keeps
    /// its other ACL entries; a read denial for another group must not get lost.
    func test_Copy_UnremovableStagedCopy_KeepsItsReadDenial() async throws {
        let file = source.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: file)
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:_www deny read", file.path]), 0)
        XCTAssertTrue(aclText(file).contains("read"), "the fixture carries the read denial")
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:everyone deny delete_child", destination.path]), 0)
        let service = FileOperationService(renameEntry: Self.failingPublication(of: "secret.txt"))

        do {
            _ = try await service.copy(urls: [file], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch is FileOperationBatchError {}

        let leftover = try XCTUnwrap(stagingEntries(in: destination).first, "the destination refuses the removal")
        let text = aclText(destination.appendingPathComponent(leftover))
        XCTAssertTrue(text.contains("deny") && text.contains("read"), "the read denial stays: \(text)")
    }

    func test_Copy_FailedPublication_RemovesStagedFolderWithDenyDeleteACL() async throws {
        let folder = try makeDenyDeleteFolder(named: "Documents")
        let service = FileOperationService(renameEntry: Self.failingPublication(of: "Documents"))

        do {
            _ = try await service.copy(urls: [folder], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.recoveryDetails, [], "nothing remains to report")
        }

        XCTAssertEqual(stagingEntries(in: destination), [], "the staged copy is removed")
        XCTAssertTrue(aclText(folder).contains("deny"), "the source keeps its ACL")
    }

    // MARK: - Staged copies that are not published are removed

    func test_Copy_FailedPublication_RemovesStagedTreeWithReadOnlyFolderAndLockedFile() async throws {
        let tree = try makeTreeWithReadOnlyFolder(in: source)
        let service = FileOperationService(renameEntry: Self.failingPublication(of: "T"))

        do {
            _ = try await service.copy(urls: [tree], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 0)
            XCTAssertEqual(error.recoveryDetails, [], "nothing remains to report")
        }

        XCTAssertEqual(stagingEntries(in: destination), [], "the staged copy is removed")
        XCTAssertTrue(isLocked(tree.appendingPathComponent("z.txt")), "the source keeps its lock")
    }

    func test_Copy_CancelledAtPublication_RemovesTheStagedTree() async throws {
        let tree = try makeTreeWithReadOnlyFolder(in: source)
        let service = FileOperationService(renameEntry: Self.failingPublication(of: "T", with: CancellationError()))

        do {
            _ = try await service.copy(urls: [tree], to: destination)
            XCTFail("the cancellation must end the copy")
        } catch is CancellationError {}

        XCTAssertEqual(stagingEntries(in: destination), [])
    }

    func test_MergeCopy_FailedPublication_RemovesTheStagedTree() async throws {
        let project = source.appendingPathComponent("Project")
        let existing = destination.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        _ = try makeTreeWithReadOnlyFolder(in: project)
        let service = FileOperationService(renameEntry: Self.failingPublication(of: "T"))

        do {
            _ = try await service.copy(urls: [project], to: destination, conflictResolver: merge)
            XCTFail("the injected publication failure must be reported")
        } catch is FileOperationBatchError {}

        XCTAssertEqual(stagingEntries(in: existing), [])
    }

    func test_Move_AcrossVolumes_FailedPublication_RemovesTheStagedTree() async throws {
        let tree = try makeTreeWithReadOnlyFolder(in: source)
        let service = FileOperationService(volumeComparison: { _, _ in false },
                                           renameEntry: Self.failingPublication(of: "T"))

        do {
            _ = try await service.move(urls: [tree], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch is FileOperationBatchError {}

        XCTAssertEqual(stagingEntries(in: destination), [])
        XCTAssertEqual(try Data(contentsOf: tree.appendingPathComponent("ro/a.txt")), Data("a".utf8), "the source stays")
    }

    /// A staged copy the cleanup cannot remove is named in the error, also after a
    /// cancel, instead of staying behind unseen.
    func test_Copy_StagedTreeThatCannotBeRemoved_IsNamedInTheError() async throws {
        let tree = source.appendingPathComponent("T")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("inner"), withIntermediateDirectories: true)
        // The destination refuses removals of its entries ("deny delete_child"). The
        // cleanup lifts locks, ACLs and modes only inside the staged copy, so the copy stays.
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:everyone deny delete_child", destination.path]), 0)

        let failing = FileOperationService(renameEntry: Self.failingPublication(of: "T"))
        do {
            _ = try await failing.copy(urls: [tree], to: destination)
            XCTFail("the injected publication failure must be reported")
        } catch let error as FileOperationBatchError {
            let leftover = try XCTUnwrap(stagingEntries(in: destination).first, "the guarded folder cannot be removed")
            XCTAssertTrue(error.localizedDescription.contains(leftover), error.localizedDescription)
        }

        let cancelledDestination = root.appendingPathComponent("dst-cancelled")
        try FileManager.default.createDirectory(at: cancelledDestination, withIntermediateDirectories: true)
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:everyone deny delete_child", cancelledDestination.path]), 0)
        let cancelling = FileOperationService(renameEntry: Self.failingPublication(of: "T", with: CancellationError()))
        do {
            _ = try await cancelling.copy(urls: [tree], to: cancelledDestination)
            XCTFail("the cancellation must end the copy")
        } catch is CancellationError {
            XCTFail("a cancelled copy that leaves a staged copy behind must name it")
        } catch {
            let leftover = try XCTUnwrap(stagingEntries(in: cancelledDestination).first)
            XCTAssertTrue(error.localizedDescription.contains(leftover), error.localizedDescription)
        }
    }
}

/// What a copy or move reports about entries it could not treat completely:
/// - a failure line that names a hidden, kept entry survives the five-line limit;
/// - a failed publish whose rollback fails too names the kept old version;
/// - a copy that lacks metadata is reported;
/// - a name stored in two Unicode forms is refused before anything is copied.
final class CopyReportingTests: XCTestCase {
    private var root: URL!
    private var source: URL { root.appendingPathComponent("src") }
    private var destination: URL { root.appendingPathComponent("dst") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CopyReporting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let overwrite: FileOperationService.ConflictResolver = { _, _ in
        FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
    }

    private func entries(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// `src/Proj` with `a.txt` and `sub/b.txt`.
    private func makeProject() throws -> URL {
        let project = source.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: project.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: project.appendingPathComponent("sub/b.txt"))
        return project
    }

    // MARK: - Kept entries in a long failure list

    func test_BatchError_ListsEveryLaterFailureThatNamesAKeptEntry() {
        let kept = "g.txt: Copied, but the old version remains alongside it as “.sudocommander-inprogress-1-g.txt”: no Trash"
        let failures = ["a: x", "b: x", "c: x", "d: x", "e: x", "f: x", kept, "h: x"]
        let description = FileOperationBatchError(action: "Copy", succeededCount: 0, failures: failures)
            .localizedDescription

        XCTAssertTrue(description.contains(kept), "the seventh failure names a kept old version: \(description)")
        XCTAssertFalse(description.contains("f: x"), "an ordinary later failure is still summed up")
        XCTAssertTrue(description.contains(String(localized: "\n… and \(2) more errors")), description)
    }

    func test_BatchError_SumsUpKeptEntriesBeyondItsLimit() {
        let total = FileOperationBatchError.shownFailureCount + FileOperationBatchError.shownKeptEntryCount + 3
        let failures = (1...total).map { "f\($0): kept as “.sudocommander-inprogress-\($0)-f\($0)”" }
        let description = FileOperationBatchError(action: "Copy", succeededCount: 0, failures: failures)
            .localizedDescription

        XCTAssertTrue(description.contains(failures[total - 4]), "the last listed kept entry")
        XCTAssertFalse(description.contains(failures[total - 3]), "beyond the limit")
        XCTAssertTrue(description.contains(String(localized: "\n… and \(3) more errors")), description)
        XCTAssertTrue(description.contains(String(localized:
            "\(3) of them left a hidden item in the destination folder. Its name begins with “\(".sudocommander-")”.")),
                      description)
    }

    func test_Cancellation_KeepsTheLinesThatNameAKeptEntry() {
        let service = FileOperationService()
        let kept = "b: failed\n" + String(localized: "The original source is preserved at “\("/d/.sudocommander-inprogress-1-b")”.")

        let move = String(localized: "Move")
        XCTAssertTrue(service.cancellation(of: move, atItem: 2, of: 3, failures: ["a: no permission"]) is CancellationError)
        let error = service.cancellation(of: move, atItem: 2, of: 3, failures: ["a: no permission", kept])
        XCTAssertEqual((error as? FileOperationError)?.message,
                       String(localized: "\(move) cancelled · Last position \(2) of \(3)") + "\n" + kept)
        for item in [0, 4] {
            let invalid = service.cancellation(of: move, atItem: item, of: 3, failures: [kept])
            XCTAssertEqual((invalid as? FileOperationError)?.message, String(localized: "\(move) cancelled") + "\n" + kept)
        }
    }

    /// Both the publish and the rollback fail: the old version exists only
    /// under the hidden backup name, so the error must name it.
    func test_Replace_PublishAndRollbackFail_ErrorNamesTheKeptOldVersion() async throws {
        let file = source.appendingPathComponent("report.txt")
        try Data("new".utf8).write(to: file)
        try Data("old".utf8).write(to: destination.appendingPathComponent("report.txt"))
        let service = FileOperationService(renameEntry: { item, parent, name, replacing in
            if name == "report.txt" { throw POSIXFileSystemError(code: EIO, message: "injected") }
            try POSIXFileSystem.rename(item, toParent: parent, name: name, replacing: replacing)
        })

        do {
            _ = try await service.copy(urls: [file], to: destination, conflictResolver: overwrite)
            XCTFail("the injected failure must be reported")
        } catch let error as FileOperationBatchError {
            let backup = try XCTUnwrap(entries(in: destination).first { $0.hasPrefix(".sudocommander-inprogress-") },
                                       "the old version is kept: \(entries(in: destination))")
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(backup)), Data("old".utf8))
            XCTAssertTrue(error.localizedDescription.contains(destination.appendingPathComponent(backup).path),
                          "the error names the kept old version: \(error.localizedDescription)")
            XCTAssertEqual(entries(in: destination), [backup], "the staged copy is removed")
        }
    }

    // MARK: - Metadata that could not be copied

    func test_Copy_IncompleteMetadata_IsReported() async throws {
        let project = try makeProject()
        let failing = FileOperationService()
        failing.allowCloneFastPath = false   // a clone carries its metadata along
        failing.copyMetadata = { _, _ in false }

        let copied = try await failing.copy(urls: [project], to: destination)
        XCTAssertEqual(copied, 1)

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Proj/sub/b.txt")), Data("b".utf8),
                       "the data is complete")
        let note = try XCTUnwrap(failing.skippedEntryNotes.first)
        let named = ["Proj/a.txt", "Proj/sub/b.txt", "Proj/sub", "Proj"]
        XCTAssertTrue(named.filter { note.contains($0) }.count >= 3, "the note names the first three: \(note)")
        XCTAssertTrue(note.hasPrefix(String(localized:
            "Permissions, dates or attributes of \(4) item(s) could not be copied completely: \("")")), note)

        let regular = FileOperationService()
        regular.allowCloneFastPath = false
        let second = destination.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        _ = try await regular.copy(urls: [project], to: second)
        XCTAssertEqual(regular.skippedEntryNotes, [], "a complete copy reports nothing")
    }

    // MARK: - A name in two Unicode forms

    /// A listing in which `folderName` stores "ä.txt" precomposed and decomposed.
    private func twinListing(in folderName: String) -> (URL) -> StoredNameListing {
        { url in
            guard url.lastPathComponent == folderName else { return POSIXFileSystem.storedNameListing(in: url) }
            let real = Array(POSIXFileSystem.storedNames(in: url).values)
            return StoredNameListing(storedNames: real + ["\u{E4}.txt", "a\u{308}.txt"])
        }
    }

    private func twinMessage(folder: String) -> String {
        FileOperationService.unicodeTwinError(name: "\u{E4}.txt", folder: URL(fileURLWithPath: "/x/\(folder)")).message
    }

    func test_StoredNameListing_FindsNamesInTwoUnicodeForms() {
        let listing = StoredNameListing(storedNames: ["b.txt", "\u{E4}.txt", "a\u{308}.txt", "\u{E4}.md", "\u{E4}.md"])
        XCTAssertEqual(listing.twins.count, 1)
        XCTAssertTrue(listing.twins.contains("a\u{308}.txt"))
        XCTAssertFalse(listing.twins.contains("\u{E4}.md"), "the same bytes twice are no twins")
        XCTAssertEqual(listing.names.count, 3)
        XCTAssertEqual(StoredNameListing(storedNames: ["a", "A"]).twins, [], "case is not a Unicode form")
    }

    func test_Copy_FolderHoldingUnicodeTwins_IsRefusedBeforeAnythingIsCopied() async throws {
        let project = try makeProject()
        for folder in ["Proj", "sub"] {
            let service = FileOperationService()
            service.storedNameListing = twinListing(in: folder)
            do {
                _ = try await service.copy(urls: [project], to: destination)
                XCTFail("twins in “\(folder)” must fail the copy")
            } catch let error as FileOperationBatchError {
                XCTAssertEqual(error.failures, ["Proj: " + twinMessage(folder: folder)])
            }
            XCTAssertEqual(entries(in: destination), [], "nothing is copied, nothing staged stays (\(folder))")
        }
    }

    func test_Merge_FolderHoldingUnicodeTwins_IsRefused() async throws {
        let project = try makeProject()
        let existing = destination.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let service = FileOperationService()
        service.storedNameListing = twinListing(in: "Proj")

        do {
            _ = try await service.copy(urls: [project], to: destination, conflictResolver: overwrite)
            XCTFail("twins must fail the merge")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures, ["Proj: " + twinMessage(folder: "Proj")])
        }
        XCTAssertEqual(entries(in: existing), [], "nothing is merged")

        do {
            _ = try await service.move(urls: [project], to: destination, conflictResolver: overwrite)
            XCTFail("twins must fail the merging move")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures, ["Proj: " + twinMessage(folder: "Proj")])
        }
        XCTAssertEqual(entries(in: existing), [], "nothing is moved")
        XCTAssertEqual(entries(in: project), ["a.txt", "sub"], "the source is complete")
    }

    func test_CopyAndMove_OfAnEntryThatHasAUnicodeTwin_AreRefused() async throws {
        let file = source.appendingPathComponent("\u{E4}.txt")
        try Data("one of two".utf8).write(to: file)
        let service = FileOperationService()
        service.storedNameListing = twinListing(in: "src")
        let expected = ["\(file.lastPathComponent): " + twinMessage(folder: "src")]

        do {
            _ = try await service.copy(urls: [file], to: destination)
            XCTFail("a twin must fail the copy")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures, expected)
        }
        do {
            _ = try await service.move(urls: [file], to: destination)
            XCTFail("a twin must fail the move")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures, expected)
        }
        // F6 on one item with a new name takes its own entry point.
        let item = FileItem(id: file.path, url: file, name: file.lastPathComponent, displayName: file.lastPathComponent,
                            kind: .regularFile, size: 10, modificationDate: nil, typeDescription: "", isHidden: false,
                            isDirectoryLike: false)
        do {
            _ = try await service.move(item: item, toExactDestination: destination.appendingPathComponent("renamed.txt"))
            XCTFail("a twin must fail the move under a new name")
        } catch let error as FileOperationError {
            XCTAssertEqual(error.message, twinMessage(folder: "src"))
        }
        XCTAssertEqual(entries(in: destination), [])
        XCTAssertEqual(try Data(contentsOf: file), Data("one of two".utf8), "the source stays")
    }
}
