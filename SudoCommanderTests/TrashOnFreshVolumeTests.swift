import XCTest
@testable import SudoCommander

/// A local volume that never had a Trash folder (a new external SSD) still has
/// a Trash: `trashItem` creates `.Trashes/<uid>` on demand, as the Finder does.
/// A lookup with `create: false` fails until that folder exists,
/// so the check must not depend on it. Otherwise replaced files are deleted for
/// good, the conflict dialog warns "gone FOR GOOD", and F8 offers permanent
/// deletion only.
///
/// The tests mount a fresh APFS disk image; they are skipped where `hdiutil`
/// cannot create or attach one. `TrashLookupFailureTests` covers the same rule
/// without an image.
final class TrashOnFreshVolumeTests: XCTestCase {

    private var root: URL { mountPoint.deletingLastPathComponent() }
    private var mountPoint: URL!

    override func setUpWithError() throws {
        mountPoint = try TestDiskVolume.mount(format: "APFS", for: self, required: false)
    }
}

/// A disposable, non-browsable volume. Cleanup never traverses a live mount.
enum TestDiskVolume {
    /// A test that promises cross-volume data protection must fail, not pass via a skip,
    /// if it cannot exercise the real filesystem. Older optional Trash checks opt out explicitly.
    static func mount(format: String, for test: XCTestCase, required: Bool = true) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FreshVolume-\(UUID().uuidString)")
        let mountPoint = root.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        // Registered before the first step that can skip. The folder goes only
        // once nothing is mounted on it — removing it while mounted would walk
        // into the volume. The mount state is read from the file system, not
        // from hdiutil's exit status: a timed-out attach may still finish.
        test.addTeardownBlock {
            if Self.isMountPoint(mountPoint, inside: root) != false {
                let detach = Self.hdiutil(["detach", "-quiet", "-force", mountPoint.path])
                guard Self.isMountPoint(mountPoint, inside: root) == false else {
                    XCTFail("Test image may still be mounted at \(mountPoint.path), left in place: \(detach.message)")
                    return
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        let image = root.appendingPathComponent("fresh.dmg")
        let create = Self.hdiutil(["create", "-quiet", "-size", "16m", "-fs", format,
                                   "-volname", "SCFreshVolume", image.path])
        try verifyMountStep(create, action: "create", required: required)
        let attach = Self.hdiutil(["attach", "-quiet", "-nobrowse", "-noverify",
                                   "-mountpoint", mountPoint.path, image.path])
        try verifyMountStep(attach, action: "attach", required: required)
        return mountPoint
    }

    private static func verifyMountStep(_ result: (succeeded: Bool, message: String), action: String, required: Bool) throws {
        guard !result.succeeded else { return }
        let reason = "hdiutil could not \(action) the disposable test image: \(result.message)"
        if required { throw NSError(domain: "TestDiskVolume", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]) }
        throw XCTSkip(reason)
    }

    /// Runs hdiutil with a time limit; a stuck call must not use up the test run.
    private static func hdiutil(_ arguments: [String], timeout: TimeInterval = 60) -> (succeeded: Bool, message: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return (false, error.localizedDescription) }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            _ = finished.wait(timeout: .now() + 10)
            return (false, "timed out after \(Int(timeout)) s")
        }
        let message = String(bytes: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus == 0, message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a volume is mounted on `url`: its device differs from that of
    /// the folder around it. `nil` when either cannot be read (state unknown).
    private static func isMountPoint(_ url: URL, inside parent: URL) -> Bool? {
        var mounted = stat(), around = stat()
        guard stat(url.path, &mounted) == 0, stat(parent.path, &around) == 0 else { return nil }
        return mounted.st_dev != around.st_dev
    }

}

extension TrashOnFreshVolumeTests {
    /// Contents of the files in the volume's Trash of the current user.
    private func trashedContents() -> [String] {
        trashedEntries().map(\.content)
    }

    /// Name and content of each file in the volume's Trash of the current user.
    private func trashedEntries() -> [(name: String, content: String)] {
        let trash = mountPoint.appendingPathComponent(".Trashes/\(getuid())")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? [])
            .filter { $0 != ".DS_Store" }.sorted()
        return names.compactMap { name in
            (try? String(contentsOf: trash.appendingPathComponent(name), encoding: .utf8)).map { (name, $0) }
        }
    }

    /// Hidden helper entries the operation left next to the destination.
    private func hiddenLeftovers(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".sudocommander-") }
    }

    private var overwrite: FileOperationService.ConflictResolver {
        { _, _ in FileOperationConflictDecision(resolution: .overwrite, applyToAll: false) }
    }

    private func fileOnVolume(_ text: String = "old") throws -> URL {
        let file = mountPoint.appendingPathComponent("f.txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func item(_ url: URL) -> FileItem {
        FileItem(id: url.path, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                 kind: .regularFile, size: 3, modificationDate: nil, typeDescription: "",
                 isHidden: false, isDirectoryLike: false)
    }

    func test_CopyOverwrite_FreshLocalVolume_OldVersionGoesToTrash() async throws {
        let destination = try fileOnVolume()
        let source = root.appendingPathComponent("f.txt")
        try "new".write(to: source, atomically: true, encoding: .utf8)

        _ = try await FileOperationService().copy(urls: [source], to: mountPoint, conflictResolver: overwrite)

        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new")
        XCTAssertEqual(trashedContents(), ["old"], "the replaced version is in the Trash, not deleted for good")
        XCTAssertEqual(trashedEntries().map(\.name), ["f.txt"],
                       "the Trash shows the real name, not the hidden temp name (Finder hides it)")
        XCTAssertEqual(try hiddenLeftovers(in: mountPoint), [])
    }

    /// Moving onto an existing file replaces it; the old version reaches the
    /// Trash under its real name too.
    func test_MoveOverwrite_OldVersionGoesToTrashUnderItsName() async throws {
        let destination = try fileOnVolume()
        let source = root.appendingPathComponent("f.txt")
        try "new".write(to: source, atomically: true, encoding: .utf8)

        _ = try await FileOperationService().move(urls: [source], to: mountPoint, conflictResolver: overwrite)

        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(trashedEntries().map(\.name), ["f.txt"])
        XCTAssertEqual(trashedContents(), ["old"])
        XCTAssertEqual(try hiddenLeftovers(in: mountPoint), [])
    }

    /// "Foo.txt" replaces "foo.txt" on a case-insensitive volume. The old
    /// version keeps its own spelling in the Trash.
    func test_CopyOverwrite_CaseOnlyName_TrashKeepsTheOldSpelling() async throws {
        try "old".write(to: mountPoint.appendingPathComponent("foo.txt"), atomically: true, encoding: .utf8)
        let source = root.appendingPathComponent("Foo.txt")
        try "new".write(to: source, atomically: true, encoding: .utf8)

        _ = try await FileOperationService().copy(urls: [source], to: mountPoint, conflictResolver: overwrite)

        XCTAssertEqual(trashedEntries().map(\.name), ["foo.txt"])
        XCTAssertEqual(trashedContents(), ["old"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mountPoint.path).filter { !$0.hasPrefix(".") },
                       ["Foo.txt"], "the new version takes the source spelling")
    }

    /// A folder merge replaces a changed file; the old version keeps its name in the Trash.
    func test_MergeCopy_ReplacedFile_GoesToTrashUnderItsName() async throws {
        let sourceProject = root.appendingPathComponent("Project")
        let destinationProject = mountPoint.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: sourceProject, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationProject, withIntermediateDirectories: true)
        try "new".write(to: sourceProject.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let old = destinationProject.appendingPathComponent("f.txt")
        try "old".write(to: old, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)

        _ = try await FileOperationService().copy(urls: [sourceProject], to: mountPoint, conflictResolver: overwrite)

        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "new")
        XCTAssertEqual(trashedEntries().map(\.name), ["f.txt"])
        XCTAssertEqual(trashedContents(), ["old"])
        XCTAssertEqual(try hiddenLeftovers(in: destinationProject), [])
    }

    func test_VolumeHasTrash_FreshLocalVolume_IsTrue() throws {
        XCTAssertTrue(TrashAvailability.volumeHasTrash(for: try fileOnVolume()))
    }

    func test_ConflictMetadata_FreshLocalVolume_HasTrash() async throws {
        let metadata = try await ConflictItemMetadata.read(at: try fileOnVolume())
        XCTAssertTrue(metadata.hasTrash, "no \"gone FOR GOOD\" warning on a local volume")
    }

    /// F8 takes the Trash path, not the network-drive path of permanent deletion.
    @MainActor
    func test_F8_FreshLocalVolume_TakesTheTrashPath() throws {
        let file = try fileOnVolume()
        let suite = "TrashOnFreshVolumeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let app = AppViewModel(
            testingLeft: PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence),
            right: PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence))
        XCTAssertEqual(app.localDeleteRoute(for: [item(file)]), .trash)
    }

    /// Permanent deletion checks each item's volume again (defense in depth)
    /// and refuses an item that belongs in the Trash.
    func test_PermanentlyDelete_FreshLocalVolume_IsRefused() async throws {
        let file = try fileOnVolume()
        do {
            _ = try await FileOperationService().permanentlyDelete(items: [item(file)])
            XCTFail("an item on a local volume must not be deleted for good")
        } catch is FileOperationBatchError {}
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "old")
    }
}

/// The same rule without a disk image. A file manager whose Trash lookup fails,
/// as on a fresh volume, works on the local, writable temp folder.
final class TrashLookupFailureTests: XCTestCase {

    /// Fails the Trash-folder lookup; optionally refuses `trashItem` like a
    /// file system without Trash support.
    private final class NoTrashFolderFileManager: FileManager {
        private let trashUnsupported: Bool
        init(trashUnsupported: Bool = false) {
            self.trashUnsupported = trashUnsupported
            super.init()
        }
        override func url(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask,
                          appropriateFor url: URL?, create shouldCreate: Bool) throws -> URL {
            if directory == .trashDirectory { throw CocoaError(.featureUnsupported) }
            return try super.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
        }
        override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
            if trashUnsupported { throw CocoaError(.featureUnsupported) }
            try super.trashItem(at: url, resultingItemURL: outResultingURL)
        }
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("TrashLookup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [dir] in try? FileManager.default.removeItem(at: dir!) }
    }

    func test_VolumeHasTrash_LookupFailsOnLocalVolume_IsTrue() throws {
        let file = dir.appendingPathComponent("f.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(TrashAvailability.volumeHasTrash(for: file, fileManager: NoTrashFolderFileManager()))
    }

    func test_PermanentlyDelete_LookupFailsOnLocalVolume_IsRefused() async throws {
        let file = dir.appendingPathComponent("f.txt")
        try "keep".write(to: file, atomically: true, encoding: .utf8)
        let item = FileItem(id: file.path, url: file, name: "f.txt", displayName: "f.txt", kind: .regularFile,
                            size: 4, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
        do {
            _ = try await FileOperationService(fileManager: NoTrashFolderFileManager()).permanentlyDelete(items: [item])
            XCTFail("an item on a local volume must not be deleted for good")
        } catch is FileOperationBatchError {}
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep")
    }

    /// The dialog promised the Trash. If `trashItem` then reports "not
    /// supported", the old version stays beside the new one; it is not deleted
    /// for good without a warning.
    func test_CopyOverwrite_TrashUnsupported_KeepsOldVersionAlongside() async throws {
        let destination = dir.appendingPathComponent("dst/f.txt")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "old".write(to: destination, atomically: true, encoding: .utf8)
        let source = dir.appendingPathComponent("f.txt")
        try "new".write(to: source, atomically: true, encoding: .utf8)
        let overwrite: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }
        let service = FileOperationService(fileManager: NoTrashFolderFileManager(trashUnsupported: true))

        do {
            _ = try await service.copy(urls: [source], to: destination.deletingLastPathComponent(), conflictResolver: overwrite)
            XCTFail("the leftover old version must be reported")
        } catch is FileOperationBatchError {}

        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".sudocommander-inprogress-") }
        XCTAssertEqual(siblings.count, 1)
        let helpers = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".sudocommander-trash-") }
        XCTAssertEqual(helpers, [], "a refused Trash leaves no staging folder behind")
        let kept = destination.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(siblings.first))
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "old")
    }
}

/// Refuses to create folders — a parent whose ACL allows replacing files but
/// not adding subfolders.
private final class NoNewFolderFileManager: FileManager {
    override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

extension TrashLookupFailureTests {
    private func hiddenBackup(in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let backup = dir.appendingPathComponent(".sudocommander-inprogress-TEST-f.txt")
        try "old".write(to: backup, atomically: true, encoding: .utf8)
        return backup
    }

    /// Without the private folder, the entry is trashed under its hidden name.
    func test_TrashUnderOriginalName_NoFolder_TrashesUnderTheHiddenName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TrashNoFolder-\(UUID().uuidString)")
        let backup = try hiddenBackup(in: dir)
        var trashed: [String] = []
        try FileOperationService.trashUnderOriginalName(
            backup, originalName: "f.txt", fileManager: NoNewFolderFileManager(), rename: POSIXFileSystem.rename,
            trash: { trashed.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) })
        XCTAssertEqual(trashed, [backup.lastPathComponent])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    /// If the rename into the private folder fails, the entry is trashed under
    /// its hidden name, and the empty folder is removed.
    func test_TrashUnderOriginalName_RenameFails_TrashesUnderTheHiddenNameAndCleansUp() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TrashNoRename-\(UUID().uuidString)")
        let backup = try hiddenBackup(in: dir)
        var trashed: [String] = []
        try FileOperationService.trashUnderOriginalName(
            backup, originalName: "f.txt", fileManager: .default,
            rename: { _, _, _, _ in throw CocoaError(.fileWriteNoPermission) },
            trash: { trashed.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) })
        XCTAssertEqual(trashed, [backup.lastPathComponent])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "no private folder left")
    }

    /// Worst case of the real-name Trash step: the Trash refuses and the
    /// entry cannot go back to its hidden name either. It must stay where it
    /// is, and the error must say where.
    func test_TrashUnderOriginalName_TrashAndRestoreFail_NamesWhereTheFileIsKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TrashRestore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let backup = dir.appendingPathComponent(".sudocommander-inprogress-TEST-f.txt")
        try "old".write(to: backup, atomically: true, encoding: .utf8)
        var renames = 0
        let renameOnce: FileOperationService.EntryRenamer = { source, parent, name, replacing in
            renames += 1
            if renames > 1 { throw CocoaError(.fileWriteNoPermission) }
            try POSIXFileSystem.rename(source, toParent: parent, name: name, replacing: replacing)
        }

        XCTAssertThrowsError(try FileOperationService.trashUnderOriginalName(
            backup, originalName: "f.txt", fileManager: .default, rename: renameOnce,
            trash: { _ in throw CocoaError(.featureUnsupported) })) { error in
            let staging = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            XCTAssertEqual(staging.count, 1, "only the private folder, which still holds the file")
            let kept = dir.appendingPathComponent(staging.first ?? "").appendingPathComponent("f.txt")
            XCTAssertEqual(try? String(contentsOf: kept, encoding: .utf8), "old")
            XCTAssertTrue(error.localizedDescription.contains(kept.path), error.localizedDescription)
        }
    }
}

/// The rule without file-system access: a found Trash folder, or a volume
/// known to be local and writable. Network and read-only volumes, and unknown
/// values, keep "no Trash".
final class TrashAvailabilityRuleTests: XCTestCase {
    func test_TrashAvailability_TrashFolderFound_HasTrash() {
        XCTAssertTrue(TrashAvailability.decide(trashFolderFound: true, volumeIsLocal: false, volumeIsReadOnly: nil))
    }

    func test_TrashAvailability_LocalWritableWithoutFolder_HasTrash() {
        XCTAssertTrue(TrashAvailability.decide(trashFolderFound: false, volumeIsLocal: true, volumeIsReadOnly: false))
    }

    func test_TrashAvailability_NetworkWithoutFolder_HasNoTrash() {
        XCTAssertFalse(TrashAvailability.decide(trashFolderFound: false, volumeIsLocal: false, volumeIsReadOnly: false))
    }

    func test_TrashAvailability_ReadOnlyOrUnknown_HasNoTrash() {
        XCTAssertFalse(TrashAvailability.decide(trashFolderFound: false, volumeIsLocal: true, volumeIsReadOnly: true))
        XCTAssertFalse(TrashAvailability.decide(trashFolderFound: false, volumeIsLocal: nil, volumeIsReadOnly: false))
        XCTAssertFalse(TrashAvailability.decide(trashFolderFound: false, volumeIsLocal: true, volumeIsReadOnly: nil))
    }

    func test_TrashAvailability_RemoteURL_HasNoTrash() throws {
        let remote = try XCTUnwrap(URL(string: "sftp://host/path/file.txt"))
        XCTAssertFalse(TrashAvailability.volumeHasTrash(for: remote))
    }
}

extension TestDiskVolume {
    /// This test needs a writable exFAT image, not just a non-APFS folder.
    /// Keep the mount separate from the source and verify ownership before
    /// detaching. If anything is ambiguous, leave it in place for inspection.
    static func archiveExFAT(for test: XCTestCase) throws -> URL {
        let files = FileManager.default
        let nonce = UUID().uuidString
        let name = "SC" + String(nonce.prefix(8))
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Archive-\(nonce)")
        let mount = root.appendingPathComponent("mnt")
        let image = root.appendingPathComponent("archive.dmg")
        guard mkdir(root.path, 0o700) == 0, mkdir(mount.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let rootID = try CopilotFileStamp(root).identity
        let mountID = try CopilotFileStamp(mount).identity
        let create = hdiutil(["create", "-quiet", "-size", "64m", "-fs", "ExFAT", "-volname", name, image.path])
        try verifyMountStep(create, action: "create", required: true)
        let imageID = try CopilotFileStamp(image).identity
        let attach = hdiutil(["attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        try verifyMountStep(attach, action: "attach", required: true)
        let device = try archiveDevice(mount, named: name, outside: rootID.device)
        test.addTeardownBlock {
            guard try CopilotFileStamp(root).identity == rootID, try CopilotFileStamp(image).identity == imageID,
                  try Self.archiveDevice(mount, named: name, outside: rootID.device) == device else {
                return XCTFail("Unverified exFAT mount left in place at \(mount.path)")
            }
            let detach = Self.hdiutil(["detach", "-quiet", mount.path])
            guard detach.succeeded, try CopilotFileStamp(root).identity == rootID,
                  try CopilotFileStamp(image).identity == imageID else {
                return XCTFail("Could not verify detach at \(mount.path): \(detach.message)")
            }
            var underlying = stat()
            if lstat(mount.path, &underlying) == 0 {
                guard underlying.st_dev == mountID.device, underlying.st_ino == mountID.inode,
                      rmdir(mount.path) == 0 else { return XCTFail("Unexpected mount point at \(mount.path)") }
            } else if errno != ENOENT {
                return XCTFail("Cannot inspect mount point at \(mount.path)")
            }
            // Never recurse into an uncertain directory or force an unmount.
            XCTAssertEqual(unlink(image.path), 0)
            XCTAssertEqual(rmdir(root.path), 0)
        }
        return mount
    }

    private static func archiveDevice(_ mount: URL, named name: String, outside device: dev_t) throws -> dev_t {
        let point = URL(fileURLWithPath: mount.path, isDirectory: true)
        let item = try CopilotFileStamp(point)
        let values = try point.resourceValues(forKeys: [
            .volumeNameKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeLocalizedFormatDescriptionKey
        ])
        var volume = statfs()
        guard item.isDirectory, item.identity.device != device, values.volumeName == name, values.volumeIsLocal == true,
              values.volumeIsReadOnly == false, statfs(point.path, &volume) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let format = withUnsafeBytes(of: &volume.f_fstypename) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        guard format?.lowercased() == "exfat" || values.volumeLocalizedFormatDescription?.lowercased() == "exfat" else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return item.identity.device
    }
}
