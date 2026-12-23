import XCTest
@testable import SudoCommander

/// Remote move/rename against a local stand-in for the server: shell commands
/// run through `/bin/sh`, SFTP requests through the system `sftp-server` over
/// pipes. No SSH connection, host or credentials are involved.
final class RemoteRenameRaceTests: XCTestCase {
    private var root: URL!
    private var shim: URL!
    private let endpoint = RemoteEndpoint(hostname: "fixture.example", user: "alice", port: nil)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-rename-\(UUID().uuidString)")
        shim = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func test_FreeRemotePath_SkipsReservedNamesBeforeCheckingServer() async throws {
        let service = RemoteFileService(commandRunner: { _, arguments in
            let command = try XCTUnwrap(arguments.last)
            XCTAssertFalse(command.contains("Report 2.txt"))
            XCTAssertTrue(command.contains("Report 3.txt") || command.contains("Report 4.txt"))
            return (command.contains("Report 3.txt") ? 0 : 1, Data(), Data())
        })
        let target = try await service.freeRemotePath(host: endpoint, dir: "/folder", name: "Report.txt",
                                                     reserving: [VolumeNameRules.folded("REPORT 2.TXT")])
        XCTAssertEqual(target, "/folder/Report 4.txt")
    }

    func test_UploadCreateOnly_RejectsAnyEntryFoundBySecondProbe() async throws {
        let folder = try XCTUnwrap(root)
        let file = folder.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: file)
        let destination = "/fixture/report 2.txt"
        for status: Int32 in [20, 21, 22] {
            let service = RemoteFileService(commandRunner: { _, arguments in
                XCTAssertTrue(arguments.last?.contains("exit 23") == true, "Only the type probe is allowed")
                return (status, Data(), Data())
            })
            for source in [file, folder] {
                do {
                    try await service.uploadFile(localURL: source, toHost: endpoint, remotePath: destination, requireNew: true)
                    XCTFail("No replacement or merge into the entry created by another writer")
                } catch let error as RemoteOperationError {
                    XCTAssertEqual(error.localizedDescription, String(localized: "Destination already exists: \(destination)"))
                }
            }
        }
    }

    func test_UploadRecovery_IsNotRepeatedInMixedOrNestedReports() {
        let detail = "Unconfirmed. Keep /fixture/.sudocommander-recovery-example"
        let action = String(localized: "Upload")
        let failure = "Ack.txt: " + detail
        let mixed = FileOperationBatchError(action: action, succeededCount: 1, failures: [failure],
                                            recoveryDetails: [detail])
        XCTAssertEqual(mixed.localizedDescription, String(localized:
            "\(action) partially failed. Succeeded: \(1), failed: \(1).\n\(failure)\("")"))
        let nested = FileOperationBatchError(action: action, succeededCount: 0, failures: ["Folder: " + failure],
                                             recoveryDetails: [detail, "Check folder permissions"])
        XCTAssertEqual(nested.localizedDescription, "Folder: " + failure + "\nCheck folder permissions")
        let repeated = FileOperationBatchError(action: action, succeededCount: 0, failures: ["Folder: " + mixed.localizedDescription],
                                               recoveryDetails: [detail])
        XCTAssertEqual(repeated.localizedDescription.components(separatedBy: detail).count, 2)
    }

    func test_UploadMissingDuringProbe_DoesNotReplaceFileOrLinkFoundAtPreparation() async throws {
        let file = root.appendingPathComponent("source")
        try Data("new".utf8).write(to: file)
        let destination = "/fixture/new.txt"
        for kind in ["file", "link"] {
            let service = RemoteFileService(commandRunner: { executable, arguments in
                let command = try XCTUnwrap(arguments.last)
                if command.contains("exit 23") { return (23, Data(), Data()) }
                if command.contains("stage_owned=no") { return (0, Data(kind.utf8), Data()) }
                if executable.contains("scp") { XCTFail("No transfer to a newly occupied destination") }
                return (0, Data(), Data())
            }, renameRunner: { _, _, _, _ in
                XCTFail("A free path must not become an overwrite")
                return .committed
            })
            do {
                try await service.uploadFile(localURL: file, toHost: endpoint, remotePath: destination)
                XCTFail("Expected a conflict with the new entry")
            } catch let error as RemoteOperationError {
                XCTAssertTrue(error.localizedDescription.contains(destination))
            }
        }
    }

    func test_UploadRefusal_IdentifiesCreationOrReplacementAndKeepsServerDetail() async throws {
        let source = root.appendingPathComponent("source.txt")
        try Data("sample".utf8).write(to: source)
        let detail = "fixture-server"
        let transaction = RemoteFileTransaction(destination: "/fixture/target.txt")
        for kind in ["new", "file", "link"] {
            let expected = kind == "new"
                ? String(localized: "Remote file creation was refused: \(detail)")
                : String(localized: "Remote file replacement was refused: \(detail)")
            for result in [SFTPRename.Outcome.notSent(detail), .rejected(code: 4, detail: detail)] {
                do {
                    _ = try await transaction.upload(localURL: source, shell: { _ in Data(kind.utf8) },
                                                     transfer: { _ in }, rename: { _, _, replace in
                        XCTAssertEqual(replace, kind != "new")
                        return result
                    })
                    XCTFail("Refused uploads must not be reported as saved")
                } catch let error as RemoteOperationError {
                    XCTAssertEqual(error.localizedDescription, expected)
                }
            }
        }
    }

    /// Runs the remote shell command locally. `writer` models another process
    /// that creates the target right after the existence check: inside a
    /// combined check-and-`mv` command (via an `mv` wrapper) or between a
    /// separate check and the following request.
    private func localShell(writer: URL?) -> RemoteFileService.CommandRunner {
        let shim = self.shim!
        if let writer {
            let script = "#!/bin/sh\nprintf concurrent > '\(writer.path)'\nexec /bin/mv \"$@\"\n"
            FileManager.default.createFile(atPath: shim.appendingPathComponent("mv").path, contents: Data(script.utf8),
                                           attributes: [.posixPermissions: 0o755])
        }
        return { _, arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", arguments.last ?? ""]
            process.environment = ["PATH": "\(shim.path):/bin:/usr/bin"]
            try process.run()
            process.waitUntilExit()
            if let writer, !FileManager.default.fileExists(atPath: writer.path) {
                try Data("concurrent".utf8).write(to: writer)
            }
            return (process.terminationStatus, Data(), Data())
        }
    }

    private static let localSFTP: RemoteFileService.PublicationRunner = { _, requests in
        await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [], requests: requests)
    }

    func test_CancelledBeforeProbeOrAfterProbe_DoesNotStartNextTransport() async throws {
        for cancelBeforeProbe in [true, false] {
            let service = RemoteFileService(commandRunner: { _, _ in
                XCTAssertFalse(cancelBeforeProbe, "a pre-cancelled command must not reach its runner")
                withUnsafeCurrentTask { $0?.cancel() }
                return (0, Data(), Data())
            }, publicationRunner: { _, _ in XCTFail("no publication after cancellation"); return .committed })
            let operation = Task {
                if cancelBeforeProbe { withUnsafeCurrentTask { $0?.cancel() } }
                try await service.rename(host: endpoint, fromPath: "/source", toPath: "/target")
            }
            do { try await operation.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        }
    }

    func test_CancelledMove_DoesNotFallBackOrHideAnUncertainReply() async throws {
        for result in [SFTPRename.Outcome.notSent("cancelled"), .rejected(code: 4, detail: "refused"),
                       .uncertain("acknowledgement missing"), .committed] {
            let service = RemoteFileService(commandRunner: { _, arguments in
                XCTAssertFalse(arguments.last?.contains("mv --") == true, "no shell move may follow cancellation")
                return (0, Data(), Data())
            }, publicationRunner: { _, _ in withUnsafeCurrentTask { $0?.cancel() }; return result })
            let operation = Task { try await service.rename(host: endpoint, fromPath: "/source", toPath: "/target") }
            switch result {
            case .committed: try await operation.value
            case .uncertain:
                do {
                    try await operation.value
                    XCTFail("The missing acknowledgement must stay visible")
                } catch let error as RemoteOperationError { XCTAssertTrue(error.message.contains("acknowledgement missing")) }
            case .notSent, .rejected:
                do { try await operation.value; XCTFail("Expected cancellation, not a retry") } catch is CancellationError {}
            }
        }
    }

    func test_UnicodeEquivalentOccupiedTargetIsNotASilentSuccess_IdenticalBytesDoNothing() async throws {
        let old = "/test/U\u{0308}.txt", new = "/test/\u{00DC}.txt"
        let probed = expectation(description: "only the spelling change checks the destination")
        probed.assertForOverFulfill = true
        let service = RemoteFileService(commandRunner: { _, _ in
            probed.fulfill()
            return (17, Data(), Data()) // same response as an occupied target
        }, publicationRunner: { _, _ in
            XCTFail("never rename onto an occupied target"); return .notSent("test")
        })
        try await service.rename(host: endpoint, fromPath: old, toPath: old)
        do {
            try await service.rename(host: endpoint, fromPath: old, toPath: new)
            XCTFail("the claimed target must produce a conflict, not success")
        } catch is RemoteOperationError {}
        await fulfillment(of: [probed], timeout: 2)
    }

    func test_SpellingOnlyRenameDoesNotFallBackToAnUnprotectedShellMove() async throws {
        let old = "/test/U\u{0308}.txt", new = "/test/\u{00DC}.txt"
        for response in [SFTPRename.Outcome.rejected(code: 4, detail: "unavailable"), .notSent("unavailable")] {
            let service = RemoteFileService(commandRunner: { _, args in
                XCTAssertFalse(args.last?.contains("mv --") == true, "no shell fallback for a spelling-only rename")
                return (0, Data(), Data())
            }, publicationRunner: { _, _ in response })
            do {
                try await service.rename(host: endpoint, fromPath: old, toPath: new)
                XCTFail("Do not report a rename the SFTP server did not perform")
            } catch is RemoteOperationError {}
        }
    }

    func test_RemoteRename_TargetCreatedAfterCheck_IsNotOverwritten() async throws {
        let source = root.appendingPathComponent("report.txt"), target = root.appendingPathComponent("final.txt")
        try Data("moved data".utf8).write(to: source)
        let service = RemoteFileService(commandRunner: localShell(writer: target), publicationRunner: Self.localSFTP)

        do {
            try await service.rename(host: endpoint, fromPath: source.path, toPath: target.path)
            XCTFail("A concurrently created target must be reported, not replaced")
        } catch is RemoteOperationError {
            // Expected: conflict.
        }

        XCTAssertEqual(try Data(contentsOf: target), Data("concurrent".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("moved data".utf8))
    }

    func test_RemoteRename_FreeTarget_MovesThroughSFTP() async throws {
        let source = root.appendingPathComponent("a dir"), target = root.appendingPathComponent("b 'dir'")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: source.appendingPathComponent("child"))
        let service = RemoteFileService(commandRunner: localShell(writer: nil), publicationRunner: Self.localSFTP)

        try await service.rename(host: endpoint, fromPath: source.path, toPath: target.path)

        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("child")), Data("x".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func test_StoppedMutationAfterObservedLocalEffect_IsNotReportedAsNotStarted() async throws {
        let marker = root.appendingPathComponent("observed")
        // Only this Python child and its owned file: exercise the production Process/pipe code without SSH.
        let script = "import pathlib,sys,time; pathlib.Path(sys.argv[1]).touch(); time.sleep(8)"
        let service = RemoteFileService()
        let operation = Task { try await service.run("/usr/bin/python3", ["-c", script, marker.path], mutationPaths: [marker.path]) }
        defer { operation.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !FileManager.default.fileExists(atPath: marker.path), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Expected uncertainty after the interrupted command") } catch {
            XCTAssertFalse(error is CancellationError)
            XCTAssertTrue(error.localizedDescription.contains(marker.path))
        }
    }

    private func moveFixture(_ names: [String]) throws -> (source: URL, target: URL, items: [FileItem]) {
        let folder = root.appendingPathComponent(UUID().uuidString)
        let source = folder.appendingPathComponent("source")
        let target = folder.appendingPathComponent("dest")
        for directory in [source, target] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for name in names { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
        let bytes = Data(names.map { "f\tf\t\($0.utf8.count)\t1.0\t\($0)\0" }.joined().utf8)
        let items = try RemoteFileService.parseDirectoryListing(bytes, host: endpoint, path: source.path, showHidden: true)
        return (source, target, items)
    }

    /// The local SFTP process really performs the rename. Losing its reply
    /// afterwards must never turn an observed effect into a safe-to-retry error.
    private func publication(from source: URL, to target: URL, cancel: Bool,
                             loseReply: Bool) -> RemoteFileService.PublicationRunner {
        { host, requests in
            guard requests.count == 1, case .rename(source.path, target.path) = requests[0] else {
                XCTFail("Only the expected core SFTP rename is allowed")
                return .notSent("unexpected request")
            }
            let result = await Self.localSFTP(host, requests)
            XCTAssertEqual(result, .committed)
            if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return loseReply ? .uncertain("missing fixture acknowledgement") : result
        }
    }

    func test_CancelDuringSFTPRename_PreservesSuccessOrNamesBothPaths() async throws {
        for loseReply in [false, true] {
            let fixture = try moveFixture(["before"])
            let source = fixture.source.appendingPathComponent("before")
            let target = fixture.source.appendingPathComponent("after")
            let runner = publication(from: source, to: target, cancel: true, loseReply: loseReply)
            let service = RemoteFileService(commandRunner: localShell(writer: nil), publicationRunner: runner)
            let op = Task { try await service.rename(host: endpoint, fromPath: source.path, toPath: target.path) }
            if loseReply {
                do { try await op.value; XCTFail("No confirmed result") } catch let error as RemoteOperationError {
                    XCTAssertTrue(error.message.contains(source.path))
                    XCTAssertTrue(error.message.contains(target.path))
                    XCTAssertTrue(error.message.contains("missing fixture acknowledgement"))
                    let detail = "missing fixture acknowledgement"
                    let old = source.path, new = target.path
                    let reason = String(localized:
                        "The server did not confirm renaming “\(old)” to “\(new)”. Check both paths before retrying. \(detail)")
                    XCTAssertEqual(error.message, reason)
                }
            } else {
                try await op.value
            }
            XCTAssertEqual(try Data(contentsOf: target), Data("before".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        }
    }

    func test_BatchMove_CancelAfterAcknowledgedFirstMoveReportsTheCountAndDoesNotStartSecond() async throws {
        let fixture = try moveFixture(["a", "b"])
        let source = fixture.source.appendingPathComponent("a")
        let target = fixture.target.appendingPathComponent("a")
        let runner = publication(from: source, to: target, cancel: true, loseReply: false)
        let shell = localShell(writer: nil)
        let service = RemoteFileService(commandRunner: { executable, args in
            XCTAssertFalse(args.last?.contains("/dest/b") == true)
            XCTAssertFalse(args.last?.contains("mv --") == true)
            return try await shell(executable, args)
        }, publicationRunner: runner)
        let job = Task {
            try await service.move(items: fixture.items, toHost: endpoint, remoteDirectory: fixture.target.path, progress: nil)
        }
        do { _ = try await job.value; XCTFail("Second move was not started") } catch {
            XCTAssertEqual(error.localizedDescription, String(localized: "Move cancelled. The server confirmed \(1) of \(2) moves."))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("a".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("b")), Data("b".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.appendingPathComponent("b").path))
    }

    func test_EffectOnlyProcessDoesNotDependOnStdout_ButReadCommandStillReturnsIt() async throws {
        let service = RemoteFileService()
        let read = try await service.run("/bin/echo", ["ack"])
        let effect = try await service.run("/bin/echo", ["not an acknowledgement"], mutationPaths: [root.path])
        XCTAssertEqual(read.stdout, Data("ack\n".utf8))
        XCTAssertTrue(effect.stdout.isEmpty)
        XCTAssertEqual(effect.status, 0)
    }

    func test_SingleUnconfirmedMove_ShowsBothPathsWithoutClaimingFailure() async throws {
        let fixture = try moveFixture(["item"])
        let source = fixture.source.appendingPathComponent("item")
        let target = fixture.target.appendingPathComponent("item")
        let runner = publication(from: source, to: target, cancel: false, loseReply: true)
        let service = RemoteFileService(commandRunner: localShell(writer: nil), publicationRunner: runner)
        do {
            _ = try await service.move(items: fixture.items, toHost: endpoint, remoteDirectory: fixture.target.path, progress: nil)
            XCTFail("The server did not confirm the move")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.failures.count, 1)
            XCTAssertEqual(batch.localizedDescription, batch.failures.first)
            for detail in [source.path, target.path, "missing fixture acknowledgement"] {
                XCTAssertEqual(batch.localizedDescription.components(separatedBy: detail).count, 2)
            }
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("item".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func test_BatchMove_StopsAfterUnacknowledgedSFTPAndKeepsPathsBeyondFiveFailures() async throws {
        try await checkLateUnconfirmedMove(cancel: true)
    }

    func test_BatchMove_UnacknowledgedSFTPWithoutCancellationKeepsPathsBeyondFiveFailures() async throws {
        try await checkLateUnconfirmedMove(cancel: false)
    }

    func test_MultipleUnconfirmedMoves_DoNotHideOrDoubleCountAdditionalFailures() async throws {
        let names = (0..<8).map { "entry\($0)" }
        let fixture = try moveFixture(names)
        let service = RemoteFileService(commandRunner: localShell(writer: nil), publicationRunner: { _, requests in
            guard case .rename(let source, _) = requests.first else {
                XCTFail("Expected rename")
                return .notSent("unexpected")
            }
            return source.hasSuffix("entry6") ? .rejected(code: 4, detail: "refused") : .uncertain("lost")
        })
        do {
            _ = try await service.move(items: fixture.items, toHost: endpoint, remoteDirectory: fixture.target.path, progress: nil)
            XCTFail("Expected unconfirmed operations")
        } catch let batch as FileOperationBatchError {
            let text = batch.localizedDescription
            XCTAssertTrue(text.contains(String(localized: "Move results · Confirmed: \(0) · Failed: \(1) · Unconfirmed: \(7)")))
            XCTAssertTrue(text.contains(String(localized: "\n… and \(1) more errors")))
            for name in names where name != "entry6" {
                for dir in [fixture.source, fixture.target] {
                    XCTAssertEqual(text.components(separatedBy: dir.appendingPathComponent(name).path).count, 2)
                }
            }
        }
    }

    private func checkLateUnconfirmedMove(cancel: Bool) async throws {
        let fixture = try moveFixture((0..<(cancel ? 7 : 6)).map { "item\($0)" })
        let source = fixture.source.appendingPathComponent("item5")
        let target = fixture.target.appendingPathComponent("item5")
        for index in 0..<5 {
            try Data("existing".utf8).write(to: fixture.target.appendingPathComponent("item\(index)"))
        }
        let runner = publication(from: source, to: target, cancel: cancel, loseReply: true)
        let shell = localShell(writer: nil)
        let service = RemoteFileService(commandRunner: { executable, args in
            XCTAssertFalse(args.last?.contains("item6") == true, "no next command after cancellation")
            XCTAssertFalse(args.last?.contains("mv --") == true)
            return try await shell(executable, args)
        }, publicationRunner: runner)
        let operation = Task {
            try await service.move(items: fixture.items, toHost: endpoint, remoteDirectory: fixture.target.path, progress: nil)
        }
        do { _ = try await operation.value; XCTFail("Expected a partial batch failure") } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 0)
            XCTAssertEqual(error.failures.count, 6)
            let summary = String(localized: "Move results · Confirmed: \(0) · Failed: \(5) · Unconfirmed: \(1)")
            XCTAssertTrue(error.localizedDescription.hasPrefix(summary))
            XCTAssertFalse(error.localizedDescription.contains(String(localized: "\n… and \(1) more errors")))
            let cancelled = String(localized: "Move cancelled. Items left to process: \(1)")
            XCTAssertEqual(error.localizedDescription.contains(cancelled), cancel)
            for detail in [source.path, target.path, "missing fixture acknowledgement"] {
                XCTAssertEqual(error.localizedDescription.components(separatedBy: detail).count, 2, "Show \(detail) exactly once")
            }
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("item5".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        if cancel {
            XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("item6")), Data("item6".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.appendingPathComponent("item6").path))
        }
    }

    private enum LateTarget: CaseIterable, Sendable {
        case free, file, folder

        func appear(at target: URL) throws {
            switch self {
            case .free: break
            case .file: try Data("concurrent".utf8).write(to: target, options: .withoutOverwriting)
            case .folder:
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                try Data("marker".utf8).write(to: target.appendingPathComponent("keep"))
            }
        }

        func check(at target: URL) throws {
            switch self {
            case .free: XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            case .file: XCTAssertEqual(try Data(contentsOf: target), Data("concurrent".utf8))
            case .folder:
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["keep"])
                XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("keep")), Data("marker".utf8))
            }
        }
    }

    func test_RemoteRename_RefusedOrUnsentSFTPLeavesBothPathsUntouched() async throws {
        try await checkRefusedMoves(rename: true)
    }

    func test_BatchMove_RefusedOrUnsentSFTPLeavesBothPathsUntouched() async throws {
        try await checkRefusedMoves(rename: false)
    }

    private func checkRefusedMoves(rename: Bool) async throws {
        for outcome in [SFTPRename.Outcome.rejected(code: 4, detail: "cross-device"), .notSent("unsupported")] {
            for lateTarget in LateTarget.allCases {
                try await checkRefusedMove(rename: rename, outcome: outcome, lateTarget: lateTarget)
            }
        }
    }

    private func checkRefusedMove(rename: Bool, outcome: SFTPRename.Outcome, lateTarget: LateTarget) async throws {
        let fixture = try moveFixture(["a.txt"])
        let source = fixture.source.appendingPathComponent("a.txt")
        let target = rename ? fixture.source.appendingPathComponent("b.txt") : fixture.target.appendingPathComponent("a.txt")
        let attempted = expectation(description: "Exactly one core SFTP request for \(outcome) and \(lateTarget)")
        attempted.assertForOverFulfill = true
        let shell = localShell(writer: nil)
        let service = RemoteFileService(commandRunner: { executable, args in
            XCTAssertFalse(args.last?.contains("mv --") == true, "No shell retry after \(outcome) for \(lateTarget)")
            return try await shell(executable, args)
        }, publicationRunner: { _, requests in
            attempted.fulfill()
            guard requests.count == 1, case .rename(source.path, target.path) = requests[0] else {
                XCTFail("Only a core SFTP rename to the exact target is allowed")
                return .notSent("unexpected request")
            }
            do { try lateTarget.appear(at: target) } catch { XCTFail("Fixture failed: \(error)") }
            return outcome
        })
        let message: String
        do {
            if rename {
                try await service.rename(host: endpoint, fromPath: source.path, toPath: target.path)
            } else {
                _ = try await service.move(items: fixture.items, toHost: endpoint, remoteDirectory: fixture.target.path, progress: nil)
            }
            XCTFail("An unperformed rename must not be reported as successful")
            message = ""
        } catch let error as RemoteOperationError where rename {
            message = error.message
        } catch let batch as FileOperationBatchError where !rename {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertEqual(batch.failures.count, 1)
            message = batch.localizedDescription
        }
        await fulfillment(of: [attempted], timeout: 1)
        XCTAssertTrue(message.contains(source.path))
        XCTAssertTrue(message.contains(target.path))
        XCTAssertEqual(try? Data(contentsOf: source), Data("a.txt".utf8))
        try lateTarget.check(at: target)
    }

    func test_RemoteRename_UncertainSFTPOutcome_DoesNotRetryWithShell() async throws {
        let source = root.appendingPathComponent("a.txt"), target = root.appendingPathComponent("b.txt")
        try Data("data".utf8).write(to: source)
        let service = RemoteFileService(commandRunner: localShell(writer: nil),
                                        publicationRunner: { _, _ in .uncertain("reply lost") })

        do {
            try await service.rename(host: endpoint, fromPath: source.path, toPath: target.path)
            XCTFail("An unconfirmed rename must be reported")
        } catch is RemoteOperationError {
            // Expected: the user must inspect both paths.
        }

        XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
