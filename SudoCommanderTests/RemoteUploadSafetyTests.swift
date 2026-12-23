import XCTest
@testable import SudoCommander

/// Uploads to an SFTP server: merges into folders, replacements of files and
/// links, recovery after lost replies, and the newer-file question.
/// The generated shell commands, SCP and SFTP run only against disposable
/// local fixtures (`FixtureTransport`). No network client, SSH configuration
/// or real server is involved.
final class RemoteUploadSafetyTests: XCTestCase {
    let endpoint = RemoteEndpoint(hostname: "fixture", user: nil, port: nil)

    /// Local stand-in for the server. `ssh` commands run in `/bin/sh` under
    /// `remoteUmask`. `scp` is modelled by a local copy, including its nesting
    /// into an existing folder. SFTP requests go to the local `sftp-server`.
    /// `calls` counts the `ssh` and `scp` commands.
    /// Fault switches:
    /// - `failingName`: the transfer of that source fails without writing.
    /// - `partialFailureName`: the transfer writes partial data, then fails.
    /// - `cancelAfterName`: the task is cancelled after the rename onto that name.
    /// - `afterTransfer`, `afterPublicationStep`: run after each transfer or each
    ///   acknowledged request of an SFTP batch, for example to change the target.
    /// - `publicationArguments`: `sftp-server` flags for the SFTP batches;
    ///   `-P <request>` denies that request.
    /// - `cleanupFailure`: `rm -f` and `rm -rf` commands fail.
    /// - `directoryModeFailure`: the final `chmod` of a folder fails.
    /// - `uncertainCommit`: a committed rename reports a lost reply.
    /// - `loseAfterRetirement`, `loseAfterPublication`: one reply is lost once
    ///   `watchedReplacement` is gone, or holds the published `file`.
    actor FixtureTransport {
        let root: URL
        let failingName: String?
        let partialFailureName: String?
        let cancelAfterName: String?
        let afterTransfer: (@Sendable () throws -> Void)?
        let afterPublicationStep: (@Sendable (SFTPRename.Request) throws -> Void)?
        let publicationArguments: [String]
        let remoteUmask: Int
        let cleanupFailure: Bool
        let uncertainCommit: Bool
        let directoryModeFailure: Bool
        let watchedReplacement: URL?
        let loseAfterRetirement: Bool
        let loseAfterPublication: Bool
        var replacementReplyLost = false
        var calls = 0

        init(root: URL, failingName: String? = nil, partialFailureName: String? = nil, cancelAfterName: String? = nil,
             remoteUmask: Int = 0o022, cleanupFailure: Bool = false, uncertainCommit: Bool = false,
             directoryModeFailure: Bool = false, watchedReplacement: URL? = nil,
             loseAfterRetirement: Bool = false, loseAfterPublication: Bool = false,
             publicationArguments: [String] = [],
             afterPublicationStep: (@Sendable (SFTPRename.Request) throws -> Void)? = nil,
             afterTransfer: (@Sendable () throws -> Void)? = nil) {
            self.root = root
            self.failingName = failingName
            self.partialFailureName = partialFailureName
            self.cancelAfterName = cancelAfterName
            self.afterTransfer = afterTransfer
            self.afterPublicationStep = afterPublicationStep
            self.publicationArguments = publicationArguments
            self.remoteUmask = remoteUmask
            self.cleanupFailure = cleanupFailure
            self.uncertainCommit = uncertainCommit
            self.directoryModeFailure = directoryModeFailure
            self.watchedReplacement = watchedReplacement
            self.loseAfterRetirement = loseAfterRetirement
            self.loseAfterPublication = loseAfterPublication
        }

        func run(_ executable: String, _ arguments: [String]) throws -> (Int32, Data, Data) {
            calls += 1
            if executable == "/usr/bin/ssh" {
                let command = try XCTUnwrap(arguments.last)
                XCTAssertTrue(command.contains(root.path), "Only owned fixture paths may be used")
                if cleanupFailure && (command.hasPrefix("rm -f --") || command.hasPrefix("rm -rf --"))
                    || directoryModeFailure && command.hasPrefix("if [ -d") && command.contains("chmod --") {
                    return (1, Data(), Data("injected cleanup/finalization failure".utf8))
                }
                let process = Process()
                let output = Pipe()
                let errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "umask \(String(remoteUmask, radix: 8))\n" + command]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = errors
                try process.run()
                let stdout = output.fileHandleForReading.readDataToEndOfFile()
                let stderr = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if shouldLoseReplacementReply() {
                    throw RemoteOperationError(message: "injected lost publication reply")
                }
                return (process.terminationStatus, stdout, stderr)
            }
            XCTAssertEqual(executable, "/usr/bin/scp")
            let source = URL(fileURLWithPath: arguments[arguments.count - 2])
            let operand = try XCTUnwrap(arguments.last)
            XCTAssertTrue(operand.hasPrefix("fixture:"))
            var target = URL(fileURLWithPath: String(operand.dropFirst("fixture:".count)))
            let scope = FileOperationService.canonicalPath(for: root) + "/"
            guard FileOperationService.canonicalPath(for: source).hasPrefix(scope),
                  FileOperationService.canonicalPath(for: target).hasPrefix(scope) else {
                XCTFail("Refusing to copy outside owned fixture paths")
                throw CocoaError(.fileWriteNoPermission)
            }
            if source.lastPathComponent == failingName {
                return (1, Data(), Data("injected transfer failure".utf8))
            }
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: target.path, isDirectory: &directory), directory.boolValue {
                target.appendPathComponent(source.lastPathComponent)
            }
            if source.lastPathComponent == partialFailureName {
                try Data("partial".utf8).write(to: target)
                return (1, Data(), Data("injected failure after partial write".utf8))
            }
            try copyLikeSCP(source, to: target)
            if arguments.contains("-p") {   // scp -p: modification time and mode bits travel along
                let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
                let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
                let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
                try FileManager.default.setAttributes([.modificationDate: modified, .posixPermissions: mode],
                                                      ofItemAtPath: target.path)
            }
            try afterTransfer?()
            return (0, Data(), Data())
        }

        func rename(source: String, destination: String, replacing: Bool) async -> SFTPRename.Outcome {
            let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [],
                                                 source: source, destination: destination, replacing: replacing)
            if (destination as NSString).lastPathComponent == cancelAfterName { withUnsafeCurrentTask { $0?.cancel() } }
            if uncertainCommit, outcome == .committed { return .uncertain("injected lost acknowledgement") }
            return outcome
        }

        private func shouldLoseReplacementReply() -> Bool {
            guard let target = watchedReplacement, !replacementReplyLost else { return false }
            let absent = (try? FileManager.default.attributesOfItem(atPath: target.path)) == nil
            if loseAfterRetirement && absent
                || loseAfterPublication && FileManager.default.fileExists(atPath: target.appendingPathComponent("file").path) {
                replacementReplyLost = true
                return true
            }
            return false
        }

        func publish(_ requests: [SFTPRename.Request]) async -> SFTPRename.Outcome {
            for (index, request) in requests.enumerated() {
                // Separate local sessions allow deterministic faults between
                // acknowledgements. Production sends this as one SFTP batch.
                let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server",
                                                      arguments: publicationArguments, requests: [request])
                if case .notSent(let detail) = outcome, index > 0 { return .uncertain(detail) }
                guard outcome == .committed else { return outcome }
                do { try afterPublicationStep?(request) } catch { return .uncertain(error.localizedDescription) }
                if shouldLoseReplacementReply() { return .uncertain("injected lost publication reply") }
            }
            return .committed
        }

        private func copyLikeSCP(_ source: URL, to target: URL) throws {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source.path, isDirectory: &directory) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            if directory.boolValue {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                    try copyLikeSCP(child, to: target.appendingPathComponent(child.lastPathComponent))
                }
            } else {
                try Data(contentsOf: source).write(to: target)
            }
        }
    }

    func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func makeService(_ transport: FixtureTransport) -> RemoteFileService {
        RemoteFileService(commandRunner: { try await transport.run($0, $1) }, renameRunner: { _, source, target, replacing in
            await transport.rename(source: source, destination: target, replacing: replacing)
        }, publicationRunner: { _, requests in await transport.publish(requests) })
    }

    func file(_ root: URL, _ path: String, _ content: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

}

extension RemoteUploadSafetyTests {
    func test_RemoteDirectoryOverwrite_PreservesExtrasAndDirectoryIdentityRecursively() async throws {
        let root = try fixture()
        _ = try file(root, "source/nested/shared", "new")
        _ = try file(root, "source/.hidden", "hidden")
        _ = try file(root, "target/nested/shared", "old")
        let extra = try file(root, "target/nested/target-only", "keep nested")
        let topExtra = try file(root, "target/target-only", "keep top")
        let target = root.appendingPathComponent("target")
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: target.path)
        let before = try FileManager.default.attributesOfItem(atPath: target.path)
        let nestedBefore = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent("nested").path)
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)

        try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                     remotePath: root.appendingPathComponent("target").path)

        XCTAssertEqual(try Data(contentsOf: extra), Data("keep nested".utf8))
        XCTAssertEqual(try Data(contentsOf: topExtra), Data("keep top".utf8))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("nested/shared")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(".hidden")), Data("hidden".utf8))
        let after = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.posixPermissions] as? NSNumber, after[.posixPermissions] as? NSNumber)
        let nestedAfter = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent("nested").path)
        XCTAssertEqual(nestedBefore[.systemFileNumber] as? NSNumber, nestedAfter[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(nestedBefore[.posixPermissions] as? NSNumber, nestedAfter[.posixPermissions] as? NSNumber)
    }

    func test_RemoteUpload_FileOntoDirectory_RefusesInsteadOfOverwritingUnconfirmedChild() async throws {
        let root = try fixture()
        let source = try file(root, "source/local.txt", "new")
        let child = try file(root, "target/local.txt", "keep")
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)

        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: root.appendingPathComponent("target").path)
            XCTFail("A file must not be copied inside an exact directory destination")
        } catch is RemoteOperationError { }

        XCTAssertEqual(try Data(contentsOf: child), Data("keep".utf8))
    }

    func test_RemoteUpload_ExistingExactDirectory_MergesWithoutSourceNameNesting() async throws {
        let root = try fixture()
        _ = try file(root, "source/file", "new")
        let extra = try file(root, "target/extra", "keep")
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)

        try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                     remotePath: root.appendingPathComponent("target").path)

        XCTAssertEqual(try Data(contentsOf: extra), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/file")), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("target/source").path))
    }

    func test_RemoteMerge_NestedFolderProtection_ContinuesSiblingsAndReportsFailure() async throws {
        let root = try fixture()
        _ = try file(root, "source/conflict", "new file")
        _ = try file(root, "source/good", "copied")
        let child = try file(root, "target/conflict/child", "keep")
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)

        do {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                     remotePath: root.appendingPathComponent("target").path)
            XCTFail("Nested file-on-directory must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures.count, 1)
            XCTAssertEqual(error.succeededCount, 1)
        }

        XCTAssertEqual(try Data(contentsOf: child), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/good")), Data("copied".utf8))
    }

    func test_RemoteMerge_TransferFailure_KeepsExtrasAndProcessesOtherChildren() async throws {
        let root = try fixture()
        _ = try file(root, "source/bad", "new")
        _ = try file(root, "source/good", "copied")
        let extra = try file(root, "target/extra", "keep")
        let transport = FixtureTransport(root: root, failingName: "bad")
        let service = makeService(transport)

        do {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                     remotePath: root.appendingPathComponent("target").path)
            XCTFail("Transfer failures must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.failures.count, 1)
            XCTAssertEqual(error.succeededCount, 1)
        }

        XCTAssertEqual(try Data(contentsOf: extra), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/good")), Data("copied".utf8))

        let source = root.appendingPathComponent("source")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let freshTarget = root.appendingPathComponent("partial-new")
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: freshTarget.path)
            XCTFail("Partial new directory must still report the failed child")
        } catch is FileOperationBatchError { }
        let attributes = try FileManager.default.attributesOfItem(atPath: freshTarget.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try Data(contentsOf: freshTarget.appendingPathComponent("good")), Data("copied".utf8))
    }

    func test_RemoteUpload_PreCancelled_DoesNotStartAnyCommand() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new")
        let target = try file(root, "target/file", "keep")
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)
        let endpoint = self.endpoint
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        }
        do {
            _ = try await task.value
            XCTFail("Pre-cancelled upload must fail without starting")
        } catch is CancellationError { }
        let calls = await transport.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    func test_RemoteUpload_PartialFileTransfer_KeepsExistingBytes() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "complete new content")
        let target = try file(root, "target/file", "original remains complete")
        let transport = FixtureTransport(root: root, partialFailureName: "file")
        let service = makeService(transport)
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Injected partial transfer must fail")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("original remains complete".utf8))
    }

    func test_RemoteUpload_NewFile_RespectsPrivateRemoteUmask() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new content")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
        let target = root.appendingPathComponent("new-file")
        let service = makeService(FixtureTransport(root: root, remoteUmask: 0o077))
        try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func test_RemoteUpload_CancelAfterTransfer_KeepsOriginalAndCleansOwnedStaging() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new")
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, afterTransfer: {
            withUnsafeCurrentTask { $0?.cancel() }
        }))
        let endpoint = self.endpoint
        let task = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do {
            _ = try await task.value
            XCTFail("Cancelled before commit")
        } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(siblings.contains { $0.hasPrefix(".sudocommander-") })
    }

    func test_CancelBeforeFilePublication_WaitsForCleanupAndReportsCancellation() async throws {
        let root = try fixture(), transport = FixtureTransport(root: root)
        let source = try file(root, "source", "new"), target = try file(root, "target", "old")
        let service = RemoteFileService(commandRunner: { try await transport.run($0, $1) }, renameRunner: { _, _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }; return .notSent("before first request")
        })
        let operation = Task { try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path) }
        do { _ = try await operation.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["source", "target"])
    }

    func test_RemoteUpload_CleanupFailure_IsCommittedWithRecoveryWarning() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new")
        let target = try file(root, "target", "old")
        let service = makeService(FixtureTransport(root: root, cleanupFailure: true))
        let warnings = try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        XCTAssertEqual(warnings.count, 1)
        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".sudocommander-recovery-") })
        XCTAssertTrue(warnings[0].contains(recovery.lastPathComponent))
        XCTAssertTrue(warnings[0].contains(".sudocommander-write-"))
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("original")), Data("old".utf8))
    }

    func test_RemoteUpload_LostCommitReply_RetainsBackupWithoutRollingBack() async throws { try await checkLostReply(inBatch: false) }

    func test_RemoteBatch_LostCommitReply_ShowsOneCompleteRecoveryMessage() async throws { try await checkLostReply(inBatch: true) }

    private func checkLostReply(inBatch: Bool) async throws {
        let root = try fixture()
        let source = try file(root, "source/Ack.txt", "new")
        let target = try file(root, "Ack.txt", "old")
        let service = makeService(FixtureTransport(root: root, uncertainCommit: true))
        do {
            if inBatch {
                let item = FileItem(id: source.path, url: source, name: "Ack.txt", displayName: "Ack.txt", kind: .regularFile,
                                    size: 3, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
                try await service.upload(items: [item], toHost: endpoint, remoteDirectory: root.path, progress: nil)
            } else {
                try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            }
            XCTFail("An unacknowledged commit is not success or definitive failure")
        } catch let error as RemoteUploadRecoveryError where !inBatch {
            XCTAssertTrue(error.message.contains(".sudocommander-recovery-"))
        } catch let batch as FileOperationBatchError where inBatch {
            let detail = try XCTUnwrap(batch.recoveryDetails.first)
            XCTAssertTrue(detail.contains(target.path) && detail.contains(".sudocommander-recovery-"))
            XCTAssertTrue(detail.contains(".sudocommander-write-") && detail.contains("injected lost acknowledgement"))
            XCTAssertEqual(FileOperationBatchError.recoveryDetails(for: batch), [detail])
            XCTAssertEqual(batch.localizedDescription, "Ack.txt: \(detail)")
            var warned = batch
            warned.warnings = ["Keep this warning"]
            XCTAssertEqual(warned.localizedDescription, "Ack.txt: \(detail)\nKeep this warning")
            let mix = FileOperationBatchError(action: batch.action, succeededCount: 1, failures: batch.failures, recoveryDetails: [detail])
            XCTAssertTrue(mix.localizedDescription.hasPrefix(String(localized:
                "\(batch.action) partially failed. Succeeded: \(1), failed: \(1).\n\("Ack.txt: " + detail)\("")")))
        }
        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".sudocommander-recovery-") })
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("original")), Data("old".utf8))
    }

    func test_RemoteBatch_RecoveryOnUnlistedFailure_RemainsVisible() {
        let detail = "Check backup in /Inbox/Ack"
        let first = Array(repeating: "file: refused", count: FileOperationBatchError.shownFailureCount)
        let batch = FileOperationBatchError(action: String(localized: "Upload"), succeededCount: 0,
                                            failures: first + ["Ack.txt: \(detail)"], recoveryDetails: [detail])
        XCTAssertTrue(batch.localizedDescription.hasSuffix("\n" + detail))
        XCTAssertEqual(FileOperationBatchError.recoveryDetails(for: batch), [detail])
    }

    /// Every commit reply of the merge is lost. The batch error lists only five
    /// failures, but the recovery paths of all six must appear in its message.
    func test_RemoteMerge_SixthUncertainCommit_RemainsVisibleThroughNestedBatches() async throws {
        let root = try fixture()
        for index in 0..<6 { _ = try file(root, "source/nested/\(index)", "new") }
        let service = makeService(FixtureTransport(root: root, uncertainCommit: true))
        do {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                         remotePath: root.appendingPathComponent("target").path)
            XCTFail("Every commit reply was lost")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.recoveryDetails.filter { $0.contains(".sudocommander-recovery-") }.count, 6)
            XCTAssertTrue(batch.recoveryDetails.contains { $0.contains("0700") && $0.contains("/target/nested") })
            for detail in batch.recoveryDetails { XCTAssertTrue(batch.localizedDescription.contains(detail)) }
            XCTAssertTrue(batch.localizedDescription.contains(root.appendingPathComponent("target/nested/5").path))
        }
    }

    func test_RemoteMerge_CancelAfterCleanupWarning_PreservesNoticeAndStopsSiblings() async throws {
        let root = try fixture()
        _ = try file(root, "source/a", "committed")
        _ = try file(root, "source/b", "not sent")
        let service = makeService(FixtureTransport(root: root, cancelAfterName: "a", cleanupFailure: true))
        let endpoint = self.endpoint
        let task = Task {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                         remotePath: root.appendingPathComponent("target").path)
        }
        do {
            _ = try await task.value
            XCTFail("Cancellation must stop the next child")
        } catch let interrupted as RemoteUploadInterruption {
            XCTAssertEqual(interrupted.details.filter { $0.contains(".sudocommander-recovery-") }.count, 1)
            XCTAssertTrue(interrupted.details.contains { $0.contains("0700") && $0.contains(root.appendingPathComponent("target").path) })
            XCTAssertTrue(interrupted.localizedDescription.contains(".sudocommander-recovery-"))
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/a")), Data("committed".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("target/b").path))
    }

    func test_RemoteMerge_FinalDirectoryModeFailure_PreservesChildRecoveryWarning() async throws {
        let root = try fixture()
        _ = try file(root, "source/file", "new")
        let service = makeService(FixtureTransport(root: root, cleanupFailure: true, directoryModeFailure: true))
        do {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                         remotePath: root.appendingPathComponent("target").path)
            XCTFail("Directory mode finalization was denied")
        } catch let recovery as RemoteUploadRecoveryError {
            XCTAssertTrue(recovery.localizedDescription.contains(".sudocommander-recovery-"))
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/file")), Data("new".utf8))
    }

    func test_RemoteUpload_SameSizeSubsecondDestinationEdit_IsPreserved() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "ours")
        let target = try file(root, "target", "old!")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.125)],
                                             ofItemAtPath: target.path)
        let service = makeService(FixtureTransport(root: root, afterTransfer: {
            try Data("edit".utf8).write(to: target)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.875)],
                                                 ofItemAtPath: target.path)
        }))
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("A changed destination must not be replaced")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: target), Data("edit".utf8))
    }

    func fixtureTool(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "Fixture tool failed: \(executable) \(arguments)")
        return data
    }

    func test_RemoteUpload_ExistingReadOnlyFile_PreservesOwnerModeACLAndExtendedAttribute() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new")
        let target = try file(root, "target", "old")
        _ = try fixtureTool("/usr/bin/xattr", ["-w", "de.example.sudocommander.fixture", "keep", target.path])
        _ = try fixtureTool("/bin/chmod", ["+a", "everyone allow readextattr", target.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: target.path)
        let before = try FileManager.default.attributesOfItem(atPath: target.path)
        let aclBefore = try XCTUnwrap(String(data: fixtureTool("/bin/ls", ["-lde", target.path]), encoding: .utf8))
            .split(separator: "\n").dropFirst()
        let service = makeService(FixtureTransport(root: root))
        try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        let after = try FileManager.default.attributesOfItem(atPath: target.path)
        for key: FileAttributeKey in [.posixPermissions, .ownerAccountID, .groupOwnerAccountID] {
            XCTAssertEqual(before[key] as? NSNumber, after[key] as? NSNumber)
        }
        XCTAssertEqual(try fixtureTool("/usr/bin/xattr", ["-p", "de.example.sudocommander.fixture", target.path]), Data("keep\n".utf8))
        let aclAfter = try XCTUnwrap(String(data: fixtureTool("/bin/ls", ["-lde", target.path]), encoding: .utf8))
            .split(separator: "\n").dropFirst()
        XCTAssertEqual(aclBefore, aclAfter)
        XCTAssertFalse(aclAfter.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
    }

    func test_RemoteUpload_HardlinkAndSymlinkTargets_ReplaceOnlySelectedEntry() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new")
        let original = try file(root, "original", "keep")
        let service = makeService(FixtureTransport(root: root))
        let hardlink = root.appendingPathComponent("hardlink")
        try FileManager.default.linkItem(at: original, to: hardlink)
        try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: hardlink.path)
        XCTAssertEqual(try Data(contentsOf: hardlink), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("keep".utf8))
        for referent in [original, root.appendingPathComponent("absent")] {
            let link = root.appendingPathComponent("link-\(referent.lastPathComponent)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: referent)
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: link.path)
            XCTAssertEqual(try Data(contentsOf: link), Data("new".utf8))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeRegular)
        }
        XCTAssertEqual(try Data(contentsOf: original), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("absent").path))
    }

    /// The preparation snapshot (`before`: device, inode, owner, group, mode,
    /// size, mtime, ctime) records both times with fractions of a second. A
    /// same-size edit within the same second differs only there.
    func test_RemoteTransaction_PreparationFingerprint_RecordsSubsecondTimes() async throws {
        let root = try fixture()
        let target = try file(root, "target", "old")
        let transaction = RemoteFileTransaction(destination: target.path)
        let transport = FixtureTransport(root: root)
        let (status, _, _) = try await transport.run("/usr/bin/ssh", [transaction.prepareScript])
        XCTAssertEqual(status, 0)
        let before = try String(contentsOfFile: transaction.recoveryDirectory + "/before", encoding: .utf8)
        let fields = before.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        XCTAssertEqual(fields.count, 8)
        XCTAssertTrue(fields[6].contains("."))
        XCTAssertTrue(fields[7].contains("."))
    }

    func test_RemoteMerge_CancelAfterFirstChild_KeepsCompletedChildAndOriginalExtras() async throws {
        let root = try fixture()
        _ = try file(root, "source/a-first", "copied")
        _ = try file(root, "source/b-next", "not copied")
        let extra = try file(root, "target/extra", "keep")
        let transport = FixtureTransport(root: root, cancelAfterName: "a-first")
        let service = makeService(transport)
        let endpoint = self.endpoint
        let task = Task {
            try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                         remotePath: root.appendingPathComponent("target").path)
        }
        do {
            _ = try await task.value
            XCTFail("Cancellation must stop before the next child")
        } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: extra), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target/a-first")), Data("copied".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("target/b-next").path))

        let source = root.appendingPathComponent("source")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let freshTarget = root.appendingPathComponent("cancelled-new")
        let newTask = Task {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: freshTarget.path)
        }
        do {
            _ = try await newTask.value
            XCTFail("Partial new directory must stop at cancellation")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(freshTarget.path))
            XCTAssertTrue(error.localizedDescription.contains("0700"))
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: freshTarget.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try Data(contentsOf: freshTarget.appendingPathComponent("a-first")), Data("copied".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshTarget.appendingPathComponent("b-next").path))
        let retry = makeService(FixtureTransport(root: root))
        try await retry.uploadFile(localURL: source, toHost: endpoint, remotePath: freshTarget.path)
        let retried = try FileManager.default.attributesOfItem(atPath: freshTarget.path)
        XCTAssertEqual((retried[.posixPermissions] as? NSNumber)?.intValue, 0o700, "retry does not chmod an existing directory")
    }

    func test_RemoteMerge_EmptyAndQuotedFolders_AreCreatedWithoutNesting() async throws {
        let root = try fixture()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("source/empty 'folder"),
                                                withIntermediateDirectories: true)
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)
        try await service.uploadFile(localURL: root.appendingPathComponent("source"), toHost: endpoint,
                                     remotePath: root.appendingPathComponent("target 'folder").path)
        var directory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("target 'folder/empty 'folder").path,
                                                    isDirectory: &directory))
        XCTAssertTrue(directory.boolValue)
    }

    func test_RemoteMerge_DestinationDirectorySymlink_DoesNotWriteThroughIt() async throws {
        let root = try fixture()
        let source = try file(root, "source/file", "new").deletingLastPathComponent()
        let original = try file(root, "outside/file", "keep")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: original.deletingLastPathComponent())
        let transport = FixtureTransport(root: root)
        let service = makeService(transport)
        do {
            try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
            XCTFail("Merge must not implicitly follow a destination symlink")
        } catch is RemoteOperationError { }
        XCTAssertEqual(try Data(contentsOf: original), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: target.path),
                       original.deletingLastPathComponent().path)
    }

    func test_RemoteBatch_Cycle_ShowsOneHeadingAndOnePrivateFolderWarning() async throws {
        try await checkCycleReport(withSuccessfulSibling: false)
    }

    func test_RemoteMerge_SourceDirectoryCycle_StopsWithFailure() async throws {
        try await checkCycleReport(withSuccessfulSibling: true)
    }

    private func checkCycleReport(withSuccessfulSibling: Bool) async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("source/Cycle", isDirectory: true)
        let target = root.appendingPathComponent("Cycle", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        if withSuccessfulSibling { _ = try file(source, "Added", "keep") }
        let back = source.appendingPathComponent("Back")
        try fm.createSymbolicLink(atPath: back.path, withDestinationPath: withSuccessfulSibling ? source.path : ".")
        let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        let link = try XCTUnwrap(children.first { $0.lastPathComponent == "Back" })
        let item = FileItem(id: source.path, url: source, name: "Cycle", displayName: "Cycle", kind: .directory,
                            size: nil, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: true)
        let transport = FixtureTransport(root: root)
        do {
            try await makeService(transport).upload(items: [item], toHost: endpoint, remoteDirectory: root.path, progress: nil)
            XCTFail("A cyclic source must not recurse indefinitely")
        } catch let batch as FileOperationBatchError {
            let action = String(localized: "Upload")
            let child = "Back: " + String(localized: "Upload stopped at a folder symlink cycle: \(link.path)")
            let detail = withSuccessfulSibling ? String(localized:
                "\(action) partially failed. Succeeded: \(1), failed: \(1).\n\(child)\("")") : child
            let failure = "Cycle: \(detail)"
            let note = String(localized:
                "The new upload folder may still have private permissions (0700). Check its contents and permissions: \(target.path)")
            XCTAssertEqual(batch.failures, [failure])
            XCTAssertEqual(batch.recoveryDetails, [note])
            XCTAssertEqual(batch.localizedDescription, String(localized: "\(action) failed.\n\(failure)\("")") + "\n" + note)
        }
        let calls = await transport.calls
        XCTAssertLessThan(calls, 10)
        XCTAssertEqual((try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), withSuccessfulSibling ? ["Added"] : [])
        if withSuccessfulSibling { XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Added")), Data("keep".utf8)) }
    }
}

/// A folder merge onto the server asks before it replaces a newer server file,
/// as the local merge does. The fixture's shell reports the remote
/// modification time with the local (BSD) `stat`.
extension RemoteUploadSafetyTests {
    /// The names the gate asked about. It needs no lock: the resolver runs on
    /// the main actor.
    final class Questions: @unchecked Sendable {
        var names: [String] = []
    }

    /// source/older.txt and source/sub/newer.txt; on the "server" the same names,
    /// older.txt an hour older and sub/newer.txt an hour newer than the source.
    private func newerFixture() throws -> URL {
        let root = try fixture()
        let now = Date()
        let dates = [(try file(root, "source/older.txt", "src-older"), now),
                     (try file(root, "source/sub/newer.txt", "src-newer"), now),
                     (try file(root, "target/older.txt", "dst-older"), now.addingTimeInterval(-3600)),
                     (try file(root, "target/sub/newer.txt", "dst-newer"), now.addingTimeInterval(3600))]
        for (url, date) in dates {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return root
    }

    private func gate(_ questions: Questions, answer: FileOperationConflictResolution?) -> FileOperationService.NewerFileGate {
        FileOperationService.NewerFileGate { source, _ in
            questions.names.append(source.lastPathComponent)
            return answer.map { FileOperationConflictDecision(resolution: $0, applyToAll: false) }
        }
    }

    private func mergeUpload(_ root: URL, gate: FileOperationService.NewerFileGate) async throws {
        try await makeService(FixtureTransport(root: root)).uploadFile(
            localURL: root.appendingPathComponent("source"), toHost: endpoint,
            remotePath: root.appendingPathComponent("target").path, newerFiles: gate)
    }

    private func text(_ root: URL, _ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_RemoteUpload_SelectionWithCollidingNames_SkipsOnlyAmbiguousGroups() async throws {
        let root = try fixture()
        let target = root.appendingPathComponent("target")
        _ = try file(root, "target/existing", "original")
        let items = try ["one/A", "two/a", "one/same", "two/same", "two/z"].map { path in
            let url = try file(root, path, path)
            return FileItem(id: url.absoluteString, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                            kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "",
                            isHidden: false, isDirectoryLike: false)
        }
        let service = makeService(FixtureTransport(root: root))
        do {
            _ = try await service.upload(items: items, toHost: endpoint, remoteDirectory: target.path, progress: nil)
            XCTFail("No batch entry may silently consume another")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 1)
            XCTAssertEqual(error.failures.count, 2)
            XCTAssertTrue(error.failures.contains { $0.contains("A, a") })
            XCTAssertTrue(error.failures.contains { $0.contains("same, same") })
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).sorted(), ["existing", "z"])
        XCTAssertEqual(try text(root, "target/existing"), "original")
        XCTAssertEqual(try text(root, "target/z"), "two/z")
    }

    func test_RemoteMerge_CaseOnlySiblings_BlocksGroupAndUploadsIndependentFile() async throws {
        // Keep both volumes inside the fixture. The mount's parent holds the other side.
        let manager = FileManager.default
        let sensitive = try XCTUnwrap(VolumeNameRules.caseSensitive(at: manager.temporaryDirectory))
        let mount = try TestDiskVolume.mount(format: sensitive ? "APFS" : "Case-sensitive APFS", for: self)
        let root = mount.deletingLastPathComponent()
        let source = (sensitive ? root : mount).appendingPathComponent("source")
        let target = (sensitive ? mount : root).appendingPathComponent("target")
        let upper = try file(source, "A", "upper bytes")
        let lower = try file(source, "a", "lower bytes")
        _ = try file(source, "z", "independent bytes")
        _ = try file(target, "extra", "existing bytes")
        XCTAssertEqual(VolumeNameRules.caseSensitive(at: source), true)
        XCTAssertEqual(VolumeNameRules.caseSensitive(at: target), false)
        for url in [upper, lower] {
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        }
        let published = Questions()
        let transport = FixtureTransport(root: root, afterTransfer: {
            let path = target.appendingPathComponent("A")
            if let content = try? String(contentsOf: path, encoding: .utf8) {
                published.names.append(content)
            }
        })
        let questions = Questions()
        var failure: FileOperationBatchError?
        do {
            try await makeService(transport).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path,
                                                        newerFiles: gate(questions, answer: .skip))
        } catch let batch as FileOperationBatchError {
            failure = batch
        }
        let finalBytes = try? text(target, "A")
        XCTAssertEqual(published.names, [], "Conflicting siblings were published. Last value: \(finalBytes ?? "absent")")
        XCTAssertEqual(failure?.succeededCount, 1)
        XCTAssertEqual(failure?.failures.count, 1)
        XCTAssertTrue(failure?.failures.first?.contains("A, a") == true, "\(failure?.failures ?? [])")
        XCTAssertTrue(questions.names.isEmpty)
        XCTAssertEqual(try text(source, "A"), "upper bytes")
        XCTAssertEqual(try text(source, "a"), "lower bytes")
        XCTAssertEqual(try text(target, "extra"), "existing bytes")
        XCTAssertEqual(try text(target, "z"), "independent bytes")
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path).sorted(), ["extra", "z"])
    }

    func test_RemoteMerge_RenameReservesSiblingNames_PreservesAllThreeContents() async throws {
        let root = try fixture()
        let first = try file(root, "source/A", "local first")
        let second = try file(root, "source/A 2", "local second")
        _ = try file(root, "target/A", "newer original")
        // "A" sorts before "A 2". The later sibling needs its own name,
        // even though the server still reports "A 2" as free on the first pass.
        let date = Date(timeIntervalSinceNow: -3600)
        let manager = FileManager.default
        for item in [first, second] {
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: item.path)
        }
        let questions = Questions()
        try await mergeUpload(root, gate: gate(questions, answer: .rename))
        XCTAssertEqual(questions.names, ["A"])
        XCTAssertEqual(try text(root, "source/A"), "local first")
        XCTAssertEqual(try text(root, "source/A 2"), "local second")
        XCTAssertEqual(try text(root, "target/A"), "newer original")
        XCTAssertEqual(try text(root, "target/A 2"), "local second")
        let names = try manager.contentsOfDirectory(atPath: root.appendingPathComponent("target").path)
        XCTAssertEqual(Set(names), ["A", "A 2", "A 3"])
        XCTAssertEqual(try? text(root, "target/A 3"), "local first")
    }

    func test_RemoteMerge_ChildAppearsInNewFolderBeforeFirstProbe_PreservesConcurrentBytes() async throws {
        let root = try fixture()
        let source = try file(root, "source/report.txt", "local bytes")
        let directory = root.appendingPathComponent("target", isDirectory: true)
        let candidate = directory.appendingPathComponent("report.txt")
        let transport = FixtureTransport(root: root)
        let created = expectation(description: "Another writer populated the new folder before the first child probe")
        let service = RemoteFileService(commandRunner: { executable, arguments in
            let result = try await transport.run(executable, arguments)
            if executable == "/usr/bin/ssh", result.0 == 0,
               arguments.last == "mkdir -m 700 -- " + RemoteLocation.shellQuote(directory.path) {
                try Data("concurrent bytes".utf8).write(to: candidate, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: candidate.path)
                XCTAssertEqual(try Data(contentsOf: candidate), Data("concurrent bytes".utf8))
                created.fulfill()
            }
            return result
        }, renameRunner: { _, staged, target, replacing in
            await transport.rename(source: staged, destination: target, replacing: replacing)
        })
        let questions = Questions()
        do {
            try await service.uploadFile(localURL: source.deletingLastPathComponent(), toHost: endpoint,
                                         remotePath: directory.path, newerFiles: gate(questions, answer: .skip), requireNew: true)
            XCTFail("No merge or replacement was authorized in the new folder")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertEqual(batch.failures.count, 1)
            XCTAssertTrue(batch.failures.first?.contains("report.txt") == true)
            XCTAssertTrue(batch.warnings.contains { $0.contains("0700") && $0.contains(directory.path) })
        }
        await fulfillment(of: [created], timeout: 1)
        XCTAssertTrue(questions.names.isEmpty)
        XCTAssertEqual(try text(root, "source/report.txt"), "local bytes")
        XCTAssertEqual(try text(root, "target/report.txt"), "concurrent bytes")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["report.txt"])
    }

    func test_RemoteMerge_NewFileAppearsBeforePreparation_PreservesConcurrentBytes() async throws {
        try await checkConcurrentCreation(renaming: false)
    }

    func test_RemoteMerge_RenameCandidateTakenBeforePreparation_PreservesBothFiles() async throws {
        try await checkConcurrentCreation(renaming: true)
    }

    /// Simulate a competing writer after the real probe returned "absent", before
    /// the upload sees that reply. Neither a new target nor Rename grants overwrite.
    private func checkConcurrentCreation(renaming: Bool) async throws {
        let root = try fixture()
        let source = try file(root, "source/report.txt", "local bytes")
        let directory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        if renaming {
            _ = try file(root, "target/report.txt", "newer original")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: source.path)
        }
        let name = renaming ? "report 2.txt" : "report.txt"
        let candidate = directory.appendingPathComponent(name)
        let transport = FixtureTransport(root: root)
        let questions = Questions()
        let created = expectation(description: "Concurrent contents verified before upload preparation")
        let service = RemoteFileService(commandRunner: { executable, arguments in
            let result = try await transport.run(executable, arguments)
            // uploadTarget signals absence with 23, remoteExists with 1.
            if executable == "/usr/bin/ssh", result.0 == (renaming ? 1 : 23),
               arguments.last?.contains(RemoteLocation.shellQuote(candidate.path)) == true {
                try Data("concurrent bytes".utf8).write(to: candidate, options: .withoutOverwriting)
                XCTAssertEqual(try Data(contentsOf: candidate), Data("concurrent bytes".utf8))
                created.fulfill()
            }
            return result
        }, renameRunner: { _, staged, target, replacing in
            await transport.rename(source: staged, destination: target, replacing: replacing)
        })
        var expected: Set<String> = ["report.txt", name]
        do {
            try await service.uploadFile(localURL: source.deletingLastPathComponent(), toHost: endpoint,
                                         remotePath: directory.path, newerFiles: gate(questions, answer: .rename))
            if renaming {
                expected.insert("report 3.txt")
            } else {
                XCTFail("An unconfirmed overwrite must stop with a conflict")
            }
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertEqual(batch.failures.count, 1)
            XCTAssertTrue(batch.failures.first?.contains("report.txt") == true)
        }
        await fulfillment(of: [created], timeout: 1)
        XCTAssertEqual(questions.names, renaming ? ["report.txt"] : [])
        XCTAssertEqual(try text(root, "source/report.txt"), "local bytes")
        XCTAssertEqual(try text(root, "target/" + name), "concurrent bytes")
        if renaming { XCTAssertEqual(try text(root, "target/report.txt"), "newer original") }
        let actual = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(actual), expected, "Only the protected files and any safely renamed copy may remain")
        if actual.contains("report 3.txt") { XCTAssertEqual(try text(root, "target/report 3.txt"), "local bytes") }
    }

    func test_RemoteMerge_SkippedNewerFileAndCycle_DoesNotCountSkipAsSuccess() async throws {
        let root = try fixture()
        let source = try file(root, "source/A.txt", "local")
        _ = try file(root, "target/A.txt", "newer")
        let manager = FileManager.default
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: source.path)
        try manager.createSymbolicLink(atPath: root.appendingPathComponent("source/Back").path, withDestinationPath: ".")
        let questions = Questions()
        do {
            try await mergeUpload(root, gate: gate(questions, answer: .skip))
            XCTFail("The cycle must fail")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0, "Skipping a newer file did not upload anything")
            XCTAssertEqual(batch.failures.count, 1)
            XCTAssertTrue(batch.failures.first?.contains("Back") == true)
        }
        XCTAssertEqual(questions.names, ["A.txt"])
        XCTAssertEqual(try text(root, "source/A.txt"), "local")
        XCTAssertEqual(try text(root, "target/A.txt"), "newer")
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.appendingPathComponent("target").path), ["A.txt"])
    }

    func test_RemoteMerge_NewerServerFile_AsksAndSkipKeepsIt() async throws {
        let root = try newerFixture()
        let questions = Questions()
        try await mergeUpload(root, gate: gate(questions, answer: .skip))
        XCTAssertEqual(questions.names, ["newer.txt"], "only the newer server file is asked about")
        XCTAssertEqual(try text(root, "target/sub/newer.txt"), "dst-newer")
        XCTAssertEqual(try text(root, "target/older.txt"), "src-older", "an older server file is replaced")
    }

    func test_RemoteMerge_NewerServerFile_OverwriteOrRename() async throws {
        let overwritten = try newerFixture()
        try await mergeUpload(overwritten, gate: gate(Questions(), answer: .overwrite))
        XCTAssertEqual(try text(overwritten, "target/sub/newer.txt"), "src-newer")

        let renamed = try newerFixture()
        try await mergeUpload(renamed, gate: gate(Questions(), answer: .rename))
        XCTAssertEqual(try text(renamed, "target/sub/newer.txt"), "dst-newer")
        XCTAssertEqual(try text(renamed, "target/sub/newer 2.txt"), "src-newer")
    }

    func test_RemoteMerge_NewerServerFile_CancelStopsTheUpload() async throws {
        let root = try newerFixture()
        do {
            try await mergeUpload(root, gate: gate(Questions(), answer: nil))
            XCTFail("Cancel in the dialog must stop the upload")
        } catch is RemoteUploadInterruption {
        } catch is CancellationError {
        }
        XCTAssertEqual(try text(root, "target/sub/newer.txt"), "dst-newer")
    }

    /// An upload onto an exact file target is not asked about again. The
    /// conflict dialog before the upload already covered it.
    func test_RemoteUpload_ExactFileTarget_IsNotAskedAgain() async throws {
        let root = try newerFixture()
        let questions = Questions()
        try await makeService(FixtureTransport(root: root)).uploadFile(
            localURL: root.appendingPathComponent("source/sub/newer.txt"), toHost: endpoint,
            remotePath: root.appendingPathComponent("target/sub/newer.txt").path,
            newerFiles: gate(questions, answer: .skip))
        XCTAssertEqual(questions.names, [])
        XCTAssertEqual(try text(root, "target/sub/newer.txt"), "src-newer")
    }

    /// Uploads keep the local modification time; finalization sets it.
    /// With the upload time on the server, a second merge of the
    /// same folder would ask about every unchanged file.
    func test_RemoteMerge_SecondUploadOfUnchangedFiles_AsksNothing() async throws {
        let root = try newerFixture()
        let lastWeek = Date().addingTimeInterval(-7 * 86_400)
        for path in ["source/older.txt", "source/sub/newer.txt"] {
            try FileManager.default.setAttributes([.modificationDate: lastWeek],
                                                  ofItemAtPath: root.appendingPathComponent(path).path)
        }
        try await mergeUpload(root, gate: gate(Questions(), answer: .overwrite))
        let questions = Questions()
        try await mergeUpload(root, gate: gate(questions, answer: .skip))
        XCTAssertEqual(questions.names, [], "the server files are as old as the local ones")
    }

    /// Modes of the staged files seen right after a transfer.
    final class ModeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Int] = []
        func add(_ mode: Int) { lock.lock(); seen.append(mode); lock.unlock() }
        var values: [Int] { lock.lock(); defer { lock.unlock() }; return seen }
    }

    /// The staged file stays private while its bytes arrive. With `scp -p` it
    /// carried the local mode bits (0666 here) until finalization, so another
    /// server user could change the bytes about to be published.
    func test_RemoteUpload_StagedFileStaysPrivateDuringTransfer() async throws {
        let root = try fixture()
        let source = try file(root, "source/open.txt", "new")
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: source.path)
        let target = try file(root, "target/open.txt", "old")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let folder = target.deletingLastPathComponent()
        let modes = ModeLog()
        let transport = FixtureTransport(root: root, afterTransfer: {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
            where name.hasPrefix(".sudocommander-write-") {
                let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
                modes.add((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1)
            }
        })
        try await makeService(transport).uploadFile(localURL: source, toHost: endpoint, remotePath: target.path)
        XCTAssertFalse(modes.values.isEmpty, "the staged file was seen")
        XCTAssertTrue(modes.values.allSatisfy { $0 >= 0 && $0 & 0o077 == 0 },
                      "staged modes: \(modes.values.map { String($0, radix: 8) })")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
    }

    /// The newer check uses the server time with its fractions of a second.
    /// Cut to whole seconds, a server file 2.7 s newer than a local file at
    /// x.2 s leads by only 1.8 s, under the two-second tolerance, and gets no
    /// question.
    func test_RemoteMerge_FractionalServerTime_CountsForTheNewerCheck() async throws {
        let root = try fixture()
        let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 3600).rounded(.down))
        let local = try file(root, "source/f.txt", "src")
        let remote = try file(root, "target/f.txt", "dst")
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(0.2)], ofItemAtPath: local.path)
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(2.9)], ofItemAtPath: remote.path)
        let questions = Questions()
        try await mergeUpload(root, gate: gate(questions, answer: .skip))
        XCTAssertEqual(questions.names, ["f.txt"])
        XCTAssertEqual(try text(root, "target/f.txt"), "dst")
    }

    /// A link inside a merged folder uploads its target's bytes, and the newer
    /// check uses the target's date. The dialog must describe the target too,
    /// not the link's own date and size.
    func test_RemoteMerge_LinkSource_IsAskedAboutWithItsTarget() async throws {
        let root = try fixture()
        let older = try file(root, "elsewhere/data.txt", "src")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: older.path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("source"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("source/link.txt"), withDestinationURL: older)
        _ = try file(root, "target/link.txt", "dst")
        let questions = Questions()
        try await mergeUpload(root, gate: gate(questions, answer: .skip))
        XCTAssertEqual(questions.names, ["data.txt"], "the dialog describes the file that would be uploaded")
        XCTAssertEqual(try text(root, "target/link.txt"), "dst")
    }

    func test_RemoteFileTransaction_ZshOctalArithmetic_AndPrivateOverwriteStage() throws {
        let root = try fixture()
        func runZsh(_ script: String) throws {
            let process = Process()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", "umask 0022\n" + script]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let errText = String(bytes: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "zsh script failed: \(errText)")
        }

        // Case 1: New 0644 file under zsh (where OCTAL_ZEROES is off).
        let newDst = root.appendingPathComponent("fresh.txt")
        let newTx = RemoteFileTransaction(destination: newDst.path)
        try runZsh(newTx.prepareScript)
        try Data("hello".utf8).write(to: URL(fileURLWithPath: newTx.stagingPath))
        try runZsh(newTx.finalizeScript(newFileMode: 0o644))
        let newMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: newTx.stagingPath)[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(newMode, 0o644, "zsh must not misinterpret 0644 as decimal (01000)")

        // Case 2: Overwriting an existing 0644 file keeps stage private (0600) during transfer,
        // then restores 0644 in finalizeScript under zsh.
        let existingDst = try file(root, "existing.txt", "old")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: existingDst.path)
        let overwriteTx = RemoteFileTransaction(destination: existingDst.path)
        try runZsh(overwriteTx.prepareScript)
        let stagedMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: overwriteTx.stagingPath)[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(stagedMode, 0o600, "staged file must stay private during overwrite transfer")
        try Data("updated".utf8).write(to: URL(fileURLWithPath: overwriteTx.stagingPath))
        try runZsh(overwriteTx.finalizeScript(newFileMode: 0o600))
        let finalMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: overwriteTx.stagingPath)[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(finalMode, 0o644, "existing target mode must be preserved under zsh")
    }
}
