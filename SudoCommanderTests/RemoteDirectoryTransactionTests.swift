import XCTest
import Darwin
@testable import SudoCommander

/// Uploading a folder onto a remote file or symlink (`RemoteDirectoryTransaction`,
/// ADR 0014). The transaction copies the original into a private
/// `.sudocommander-directory-…` recovery folder and stages the tree there. An SFTP
/// batch then tries every operation the publication needs on a `probe` folder and
/// sets the staged files' modes: the "protocol preparation". The publication
/// removes ("retires") the original, creates the folder and hard-links the staged
/// files into it. The recovery folder is removed last. The tests inject faults
/// between these steps through `FixtureTransport`.
extension RemoteUploadSafetyTests {
    func test_UploadOfDirectoryLink_PreservesRelativeNamesForNewMergedAndStagedFolders() async throws {
        let root = try fixture(), fm = FileManager.default
        _ = try file(root, "content/library/file", "payload")
        let link = root.appendingPathComponent("alias", isDirectory: false)
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("content"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("content/version").path, withDestinationPath: "library")
        let service = makeService(FixtureTransport(root: root))
        let keep = try file(root, "existing/keep", "old")
        _ = try file(root, "replaced", "old-file")
        for name in ["fresh", "existing", "replaced"] {
            let target = root.appendingPathComponent(name)
            do {
                try await service.uploadFile(localURL: link, toHost: endpoint, remotePath: target.path)
                for path in ["library/file", "version/file"] {
                    XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(path)), Data("payload".utf8), name)
                }
            } catch { XCTFail("\(name): \(error.localizedDescription)") }
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data("old".utf8))
    }

    func test_UnconfirmedNewFolderReservation_ReportsPossiblyPrivateFolderWithoutDeletingIt() async throws {
        try await checkUnconfirmedReservation(cancel: true)
    }

    func test_LostNewFolderReplyWithoutUserCancellation_ReportsPossiblyPrivateFolder() async throws {
        try await checkUnconfirmedReservation(cancel: false)
    }

    private func checkUnconfirmedReservation(cancel: Bool) async throws {
        let root = try fixture(), transport = FixtureTransport(root: root)
        let source = try file(root, "source/file", "original").deletingLastPathComponent()
        let target = root.appendingPathComponent("target")
        let service = RemoteFileService(commandRunner: { executable, args in
            let result = try await transport.run(executable, args)
            if args.last?.hasPrefix("mkdir -m 700 --") == true {
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                return (255, Data(), Data())
            }
            return result
        })
        let job = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do { _ = try await job.value; XCTFail("No confirmed reservation") } catch {
            XCTAssertTrue(error.localizedDescription.contains(target.path))
            XCTAssertTrue(error.localizedDescription.contains("0700"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func test_UnreadableLocalDirectory_DoesNotReserveRemoteName() async throws {
        let root = try fixture(), fm = FileManager.default
        let source = try file(root, "source/child", "original").deletingLastPathComponent()
        let target = root.appendingPathComponent("new-folder")
        let existing = try file(root, "existing", "unrelated")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path) }
        try XCTSkipIf(fm.isReadableFile(atPath: source.path), "This account can read mode-000 directories.")
        let service = makeService(FixtureTransport(root: root))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("An unreadable directory is not an empty successful upload")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: existing), Data("unrelated".utf8))
    }

    private func recoveryDirectory(_ root: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".sudocommander-directory-") }
        XCTAssertEqual(entries.count, 1)
        return try XCTUnwrap(entries.first)
    }

    private func assertNoDirectoryRecovery(_ root: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix(".sudocommander-directory-") }, file: file, line: line)
    }

    func test_RemoteFolderOnFile_EditDuringProtocolPreparation_IsPreserved() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterPublicationStep: { request in
            if case .permissions(let path, _) = request, path.hasSuffix("/tree/file") {
                try Data("concurrent edit".utf8).write(to: target)
            }
        }))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Original must be revalidated after potentially slow preparation")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("concurrent edit".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_ExistingStagedLeaf_FailsBeforeOriginalRetirement() async throws {
        let root = try fixture()
        _ = try file(root, "source/a", "first")
        let source = try file(root, "source/b", "second").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterTransfer: {
            let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(".sudocommander-directory-") })
            // Models a name-equivalence collision on the remote filesystem.
            try Data("already reserved".utf8).write(to: recovery.appendingPathComponent("tree/b"))
        }))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("A staged leaf must be exclusively reserved before transfer")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_PartialUpload_PreservesOriginalAndCleansOwnedStaging() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, partialFailureName: "file"))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Partial upload must fail")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_CancellationBeforePublication_PreservesOriginalAndCleansStaging() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterTransfer: { withUnsafeCurrentTask { $0?.cancel() } }))
        let operation = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do { _ = try await operation.value; XCTFail("Cancelled upload must stop") } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_CancellationAfterRetirement_StopsAndRetainsRecovery() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterPublicationStep: { request in
            if case .remove(let path) = request, path == target.path { withUnsafeCurrentTask { $0?.cancel() } }
        }))
        let operation = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do {
            _ = try await operation.value
            XCTFail("Publication must stop after cancellation")
        } catch let error as RemoteUploadInterruption {
            XCTAssertTrue(error.details.joined().contains("/original"))
            XCTAssertTrue(error.details.joined().contains("/tree"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let recovery = try recoveryDirectory(root)
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("original")), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("tree/file")), Data("new".utf8))
    }

    func test_RemoteFolderOnFile_CancelDuringProtocolPreparation_LeavesOriginalAndNoRecovery() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterPublicationStep: { request in
            if case .mkdir(let path, _) = request, path.hasSuffix("/probe") { withUnsafeCurrentTask { $0?.cancel() } }
        }))
        let operation = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do { _ = try await operation.value; XCTFail("Cancelled preparation must stop") } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_CancellationAfterFinalAcknowledgement_RemainsSuccess() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterPublicationStep: { request in
            if case .permissions(let path, _) = request, path == target.path { withUnsafeCurrentTask { $0?.cancel() } }
        }))
        let operation = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        let warnings = try await operation.value
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_ConcurrentDirectoryAfterRetirement_IsNeverReplacedOrNested() async throws {
        for populated in [false, true] {
            let root = try fixture()
            let source = try file(root, "source/file", "new").deletingLastPathComponent()
            let target = try file(root, "target", "old")
            let service = makeService(FixtureTransport(root: root, afterPublicationStep: { request in
                if case .remove(let path) = request, path == target.path {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                    if populated { try Data("keep".utf8).write(to: target.appendingPathComponent("child")) }
                }
            }))
            do {
                try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
                XCTFail("Exclusive mkdir must reject a concurrent folder")
            } catch is RemoteUploadRecoveryError { }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), populated ? ["child"] : [])
            if populated { XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("child")), Data("keep".utf8)) }
            let recovery = try recoveryDirectory(root)
            XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("original")), Data("old".utf8))
            XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("tree/file")), Data("new".utf8))
        }
    }

    func test_RemoteFolderOnFile_DeniedProtocolOperations_DoNotRetireOriginal() async throws {
        for denied in ["mkdir", "setstat", "remove", "hardlink"] {
            let root = try fixture()
            let source = try file(root, "source/file", "new").deletingLastPathComponent()
            let target = try file(root, "target", "old")
            let transport = FixtureTransport(root: root, publicationArguments: ["-P", denied])
            do {
                try await makeService(transport).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
                XCTFail("Denied operation must fail before original retirement: \(denied)")
            } catch is RemoteOperationError { }
            XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
            try assertNoDirectoryRecovery(root)
        }
    }

    func test_RemoteFolderOnFile_ReadOnlyTree_RespectsModesAndUmaskWithoutCleanupChmod() async throws {
        let root = try fixture()
        let leaf = try file(root, "source/nested/file", "new")
        let nested = leaf.deletingLastPathComponent(), source = nested.deletingLastPathComponent()
        let target = try file(root, "target", "old")
        for directory in [nested, source] {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: leaf.path)
        defer {
            for directory in [source, nested, target, target.appendingPathComponent("nested")] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            }
        }
        try await makeService(FixtureTransport(root: root, remoteUmask: 0o077))
            .uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("nested/file")), Data("new".utf8))
        for directory in [target, target.appendingPathComponent("nested")] {
            let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o500)
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent("nested/file").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o400)
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_EmptyQuotedTree_DoesNotRequireHardlinkSupport() async throws {
        let root = try fixture(), source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("empty '\n[é]"), withIntermediateDirectories: true)
        let target = try file(root, "target '\n[é]", "old")
        try await makeService(FixtureTransport(root: root, publicationArguments: ["-P", "hardlink"]))
            .uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["empty '\n[é]"])
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_LinkedOriginal_ReplacesOnlySelectedEntry() async throws {
        for symbolic in [false, true] {
            let root = try fixture()
            let source = try file(root, "source/file", "new").deletingLastPathComponent()
            let original = try file(root, "original", "keep"), target = root.appendingPathComponent("target")
            if symbolic {
                try FileManager.default.createSymbolicLink(at: target, withDestinationURL: original)
            } else { try FileManager.default.linkItem(at: original, to: target) }
            try await makeService(FixtureTransport(root: root)).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTAssertEqual(try Data(contentsOf: original), Data("keep".utf8))
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
            try assertNoDirectoryRecovery(root)
        }
    }

    func test_RemoteFolderOnFile_CleanupFailure_ReturnsSuccessWarningWithoutChangingPublishedMode() async throws {
        let root = try fixture()
        let leaf = try file(root, "source/file", "new"), source = leaf.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: leaf.path)
        let target = try file(root, "target", "old")
        let warnings = try await makeService(FixtureTransport(root: root, cleanupFailure: true))
            .uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        let recovery = try recoveryDirectory(root)
        XCTAssertEqual(warnings.count, 1)
        // contentsOfDirectory resolves /var to /private/var on this host. The
        // warning must name the remote spelling, not a locally resolved alias.
        let reportedPath = root.appendingPathComponent(recovery.lastPathComponent).path
        XCTAssertTrue(warnings[0].contains(reportedPath))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("original")), Data("old".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent("file").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func test_RemoteFolderOnFile_SourceCycle_FailsBeforeRemoteMutation() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("loop"), withDestinationURL: source)
        let target = try file(root, "target", "old"), transport = FixtureTransport(root: root)
        do {
            try await makeService(transport).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("A source cycle must stop before preparing the replacement")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        let calls = await transport.calls
        XCTAssertEqual(calls, 1, "Only initial destination classification is needed")
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_SourceFIFO_FailsBeforeRemoteMutation() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        XCTAssertEqual(mkfifo(source.appendingPathComponent("fifo").path, 0o600), 0)
        let target = try file(root, "target", "old"), transport = FixtureTransport(root: root)
        do {
            try await makeService(transport).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("A FIFO must not enter a complete staged tree or block transfer")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        let calls = await transport.calls
        XCTAssertEqual(calls, 1)
        try assertNoDirectoryRecovery(root)
    }

    func test_RemoteFolderOnFile_SymlinkRecovery_PreservesLinkTargetAndOwner() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let original = try file(root, "original", "keep"), target = root.appendingPathComponent("target")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: original)
        let before = try FileManager.default.attributesOfItem(atPath: target.path)
        let service = makeService(FixtureTransport(root: root, watchedReplacement: target, loseAfterRetirement: true))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Lost retirement reply must be reported")
        } catch is RemoteUploadRecoveryError { }
        let backup = try recoveryDirectory(root).appendingPathComponent("original")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: backup.path), original.path)
        let after = try FileManager.default.attributesOfItem(atPath: backup.path)
        XCTAssertEqual(after[.ownerAccountID] as? NSNumber, before[.ownerAccountID] as? NSNumber)
        XCTAssertEqual(after[.groupOwnerAccountID] as? NSNumber, before[.groupOwnerAccountID] as? NSNumber)
        XCTAssertEqual(try Data(contentsOf: original), Data("keep".utf8))
    }

    func test_RemoteFolderOnFile_RecoverySnapshot_PreservesMetadataBehindPrivateContainer() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        _ = try fixtureTool("/usr/bin/xattr", ["-w", "de.example.sudocommander.fixture", "keep", target.path])
        _ = try fixtureTool("/bin/chmod", ["+a", "everyone allow readextattr", target.path])
        _ = try fixtureTool("/bin/chmod", ["+a", "everyone allow list,search,directory_inherit", root.path])
        let service = makeService(FixtureTransport(root: root, watchedReplacement: target, loseAfterRetirement: true))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Lost retirement reply must be reported")
        } catch is RemoteUploadRecoveryError { }
        let recovery = try recoveryDirectory(root), backup = recovery.appendingPathComponent("original")
        XCTAssertEqual(try Data(contentsOf: backup), Data("old".utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual(try fixtureTool("/usr/bin/xattr", ["-p", "de.example.sudocommander.fixture", backup.path]), Data("keep\n".utf8))
        let backupACL = try XCTUnwrap(String(data: fixtureTool("/bin/ls", ["-lde", backup.path]), encoding: .utf8))
        XCTAssertTrue(backupACL.contains("everyone allow readextattr"))
        let containerACL = try XCTUnwrap(String(data: fixtureTool("/bin/ls", ["-lde", recovery.path]), encoding: .utf8))
        XCTAssertFalse(containerACL.contains("everyone allow"), "Inherited ACL must not bypass recovery directory privacy")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: recovery.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func test_RemoteFolderOnFile_TargetChangesToDirectoryDuringUpload_IsPreserved() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old file")
        let transport = FixtureTransport(root: root, afterTransfer: {
            try FileManager.default.removeItem(at: target)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data("concurrent child".utf8).write(to: target.appendingPathComponent("child"))
        })
        let service = makeService(transport)
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("A concurrently created directory must not be backed up and deleted")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("child")), Data("concurrent child".utf8))
    }

    func test_RemoteFolderOnFile_ReplacesOnlyTheConfirmedFile() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old file")
        let extra = try file(root, "neighbor", "keep")
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)
        try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: extra), Data("keep".utf8))
    }

    func test_RemoteFolderOnFile_LostRetirementReply_RetainsStagedTreeAndNamesRecovery() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, watchedReplacement: target, loseAfterRetirement: true))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Injected lost reply must be reported")
        } catch let error as RemoteUploadRecoveryError {
            XCTAssertTrue(error.message.contains(".sudocommander-"))
        } catch { XCTFail("Expected actionable recovery details, got \(error)") }
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let staged = entries.filter { $0.lastPathComponent.hasPrefix(".sudocommander-") }
        XCTAssertTrue(staged.contains {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("file").path)
                || FileManager.default.fileExists(atPath: $0.appendingPathComponent("tree/file").path)
        }, "The complete staged tree must remain available")
    }

    func test_RemoteFolderOnFile_LostPublicationReply_DoesNotNestBackupOrDeleteEvidence() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, watchedReplacement: target, loseAfterPublication: true))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Injected lost reply must be reported")
        } catch let error as RemoteUploadRecoveryError {
            XCTAssertTrue(error.message.contains(".sudocommander-"))
        } catch { XCTFail("Expected actionable recovery details, got \(error)") }
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: target.path)
        XCTAssertEqual(entries, ["file"], "A speculative rollback must not nest the old file inside the new directory")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(siblings.contains { $0.hasPrefix(".sudocommander-") }, "Recovery evidence must not be removed")
    }

    func test_RemoteMerge_NewPrivateAndReadOnlyDirectories_PreserveSourceModes() async throws {
        let root = try fixture()
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)
        for mode in [0o700, 0o500] {
            let source = try file(root, "source-\(mode)/file", "private").deletingLastPathComponent()
            let target = root.appendingPathComponent("target-\(mode)")
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: source.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            }
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("private".utf8))
        }
    }
}
