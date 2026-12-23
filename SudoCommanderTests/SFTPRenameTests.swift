import XCTest
@testable import SudoCommander

/// `SFTPRename` against the system `sftp-server` over local pipes, and against
/// small Python peers for faults the real server does not produce. No SSH,
/// network, configuration or authentication is involved.
final class SFTPRenameTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func rename(_ source: URL, _ target: URL, replacing: Bool = true) async -> SFTPRename.Outcome {
        await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [],
                                 source: source.path, destination: target.path, replacing: replacing)
    }

    func test_SFTPRename_ExistingFile_AtomicallyReplacesExactQuotedUnicodePath() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage 'é\n[1]")
        let target = root.appendingPathComponent("target '\n[1]")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target)
        let result = await rename(source, target)
        XCTAssertEqual(result, .committed)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func test_SFTPRename_DirectoryTarget_NeverNestsOrReplacesFolder() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage")
        let target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let child = target.appendingPathComponent("keep")
        try Data("old".utf8).write(to: child)
        let result = await rename(source, target)
        guard case .rejected = result else { return XCTFail("Expected rejection, got \(result)") }
        XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: child), Data("old".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("stage").path))
    }

    func test_SFTPRename_NoClobber_PreservesConcurrentFileAndDanglingLink() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage")
        let target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try Data("keep".utf8).write(to: target)
        let first = await rename(source, target, replacing: false)
        guard case .rejected = first else { return XCTFail("Expected conflict, got \(first)") }
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: "absent")
        let second = await rename(source, target, replacing: false)
        guard case .rejected = second else { return XCTFail("Expected link conflict, got \(second)") }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: target.path), "absent")
        XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
    }

    func test_SFTPRename_TargetSymlink_ReplacesEntryWithoutWritingReferent() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage")
        let target = root.appendingPathComponent("target")
        let referent = root.appendingPathComponent("referent")
        try Data("new".utf8).write(to: source)
        try Data("keep".utf8).write(to: referent)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: referent)
        let result = await rename(source, target)
        XCTAssertEqual(result, .committed)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: referent), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType, .typeRegular)
    }

    func test_SFTPRename_UnsupportedAtomicExtension_DoesNotSendMutation() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage")
        let target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try Data("keep".utf8).write(to: target)
        let result = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: ["-P", "posix-rename"],
                                             source: source.path, destination: target.path, replacing: true)
        guard case .notSent = result else { return XCTFail("Expected unavailable extension, got \(result)") }
        XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    func test_SFTPRename_MalformedWrongIDAndTruncatedStatus_AreNotSuccess() {
        // SSH_FXP_STATUS (101), request id 1, SSH_FX_OK, empty message and language tag.
        let success = Data([101, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(try SFTPRename.parseStatus(success), .committed)
        XCTAssertThrowsError(try SFTPRename.parseStatus(success.dropLast()))
        var wrongID = success
        wrongID[4] = 2
        XCTAssertThrowsError(try SFTPRename.parseStatus(wrongID))
        XCTAssertThrowsError(try SFTPRename.parseStatus(success + Data([0])))
        XCTAssertThrowsError(try SFTPRename.parseStatus(Data()))
    }

    func test_SFTPRename_HandshakeTimeout_IsBoundedAndNotDispatched() async {
        let start = Date()
        let result = await SFTPRename.perform(executable: "/bin/sleep", arguments: ["10"],
                                             source: "/unused-source", destination: "/unused-destination",
                                             replacing: true, timeout: 0.1)
        guard case .notSent = result else { return XCTFail("Expected pre-dispatch timeout, got \(result)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func test_CancelWhilePeerWithholdsVersion_StopsSingleAndBatchBeforeTimeout() async throws {
        let root = try fixture()
        for single in [true, false] {
            let marker = root.appendingPathComponent(single ? "single" : "batch")
            let script = "import pathlib,sys,time; assert len(sys.stdin.buffer.read(9)) == 9; " +
                "pathlib.Path(sys.argv[1]).touch(); time.sleep(8)"
            let arguments = ["-c", script, marker.path]
            let operation = Task {
                if single {
                    return await SFTPRename.perform(executable: "/usr/bin/python3", arguments: arguments, source: "/unused",
                                                    destination: "/unused-target", replacing: false, timeout: 4)
                }
                return await SFTPRename.perform(executable: "/usr/bin/python3", arguments: arguments,
                                                requests: [.rename("/unused", "/unused-target")], timeout: 4)
            }
            defer { operation.cancel() }
            try await waitForPeer(marker)
            let start = ProcessInfo.processInfo.systemUptime
            operation.cancel()
            let outcome = await operation.value
            guard case .notSent = outcome else { return XCTFail("Handshake is not a mutation: \(outcome)") }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5, "must not wait out the four-second handshake")
        }
    }

    private func waitForPeer(_ marker: URL) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !FileManager.default.fileExists(atPath: marker.path) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CocoaError(.fileReadNoSuchFile) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func test_ProcessGate_PreCancelledDoesNotLaunchAndRunningInterruptibleChildIsReaped() throws {
        let marker = try fixture().appendingPathComponent("launched")
        let blocked = RemoteProcessGate(), child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        child.arguments = [marker.path]
        blocked.cancel()
        XCTAssertThrowsError(try blocked.launch(child, interruptOnCancel: true)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let active = RemoteProcessGate(), sleepy = Process()
        sleepy.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleepy.arguments = ["4"]
        try active.launch(sleepy, interruptOnCancel: true)
        active.cancel()
        sleepy.waitUntilExit()
        XCTAssertEqual(sleepy.terminationReason, .uncaughtSignal)
    }

    func test_SFTPRename_IgnoredTerminationAndInheritedPipes_StillTimesOut() async {
        // Both parent and descendant ignore SIGTERM. The child keeps stdout
        // open for 4 seconds; a pipe EOF is therefore not a timeout mechanism.
        let script = "import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); os.fork(); time.sleep(4)"
        let start = Date()
        let result = await SFTPRename.perform(executable: "/usr/bin/python3", arguments: ["-c", script],
                                             source: "/unused", destination: "/unused-target", replacing: true, timeout: 0.3)
        guard case .notSent = result else { return XCTFail("Expected no dispatch, got \(result)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func test_SFTPRename_NewFile_HardlinkPublicationLeavesStageForClientCleanup() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage"), target = root.appendingPathComponent("new")
        try Data("new".utf8).write(to: source)
        let result = await rename(source, target, replacing: false)
        XCTAssertEqual(result, .committed)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: source.path)[.systemFileNumber] as? NSNumber,
                       try FileManager.default.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber)
    }

    func test_SFTPBatch_ExactFileToDirectoryPublication_PublishesAndAppliesMode() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("stage"), target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target)
        let requests: [SFTPRename.Request] = [.remove(target.path), .mkdir(target.path, 0o700),
            .hardlink(source.path, target.appendingPathComponent("file").path), .permissions(target.path, 0o500)]
        let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [], requests: requests)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path) }
        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file")), Data("new".utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue, 0o500)
        XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
    }

    func test_SFTPPlainRename_ExistingTargets_AreRejectedAndPreserved() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("source")
        try Data("new".utf8).write(to: source)
        let file = root.appendingPathComponent("file"), folder = root.appendingPathComponent("folder")
        try Data("keep".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for target in [file, folder] {
            let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [],
                                                   requests: [.rename(source.path, target.path)])
            guard case .rejected = outcome else { return XCTFail("Existing \(target.lastPathComponent) must survive: \(outcome)") }
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try Data(contentsOf: source), Data("new".utf8))
    }

    func test_SFTPPlainRename_FolderToNewName_MovesLiterally() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("source dir")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: source.appendingPathComponent("child"))
        let target = root.appendingPathComponent("renamed 'dir'")
        let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [],
                                               requests: [.rename(source.path, target.path)])
        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("child")), Data("x".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func test_SFTPBatch_RemoveAndMkdir_RefuseExistingDirectoriesWithoutNesting() async throws {
        let root = try fixture(), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let before = try FileManager.default.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
        for requests: [SFTPRename.Request] in [[.remove(target.path)], [.mkdir(target.path, 0o700)]] {
            let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: [], requests: requests)
            guard case .rejected = outcome else { return XCTFail("Existing directory must survive: \(outcome)") }
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber, before)
        }
    }

    func test_SFTPBatch_MissingHardlinkCapability_DoesNotRetireOriginal() async throws {
        let root = try fixture(), target = root.appendingPathComponent("target")
        try Data("old".utf8).write(to: target)
        let requests: [SFTPRename.Request] = [.remove(target.path), .mkdir(target.path, 0o700),
            .hardlink(root.appendingPathComponent("unused").path, target.appendingPathComponent("file").path)]
        let outcome = await SFTPRename.perform(executable: "/usr/libexec/sftp-server", arguments: ["-P", "hardlink"], requests: requests)
        guard case .notSent = outcome else { return XCTFail("Missing capability must be pre-dispatch: \(outcome)") }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    }

    /// Python peer that answers a batch of three removes and logs each request
    /// number to `root/requests`. `mode` injects one fault: `wrong-id` answers
    /// request 2 with id 1; `reject` answers it with status 3 (permission
    /// denied); `cancel` waits after request 1 until a `continue` file appears.
    private func batchFaultServer(_ root: URL, mode: String) async -> SFTPRename.Outcome {
        let script = #"""
        import os, struct, sys, time
        number = lambda n: struct.pack('>I', n)
        def frame():
            size = sys.stdin.buffer.read(4)
            if len(size) != 4: sys.exit(0)
            return sys.stdin.buffer.read(struct.unpack('>I', size)[0])
        def send(data):
            sys.stdout.buffer.write(number(len(data)) + data)
            sys.stdout.buffer.flush()
        assert frame() == b'\x01' + number(3)
        send(b'\x02' + number(3))
        root, mode = sys.argv[1:]
        for index in range(1, 4):
            request = frame()
            assert request[:5] == b'\x0d' + number(index)
            with open(root + '/requests', 'ab') as log: log.write(bytes([index]))
            if mode == 'cancel' and index == 1:
                deadline = time.monotonic() + 5
                while not os.path.exists(root + '/continue') and time.monotonic() < deadline: time.sleep(0.01)
                assert os.path.exists(root + '/continue')
            reply_id = 1 if mode == 'wrong-id' and index == 2 else index
            status = 3 if mode == 'reject' and index == 2 else 0
            send(b'\x65' + number(reply_id) + number(status) + number(0) + number(0))
        """#
        return await SFTPRename.perform(executable: "/usr/bin/python3", arguments: ["-c", script, root.path, mode],
                                       requests: [.remove(root.path + "/one"), .remove(root.path + "/two"),
                                                  .remove(root.path + "/three")], timeout: 5)
    }

    func test_SFTPBatch_LaterWrongIDOrRejection_StopsBeforeThirdRequest() async throws {
        for mode in ["wrong-id", "reject"] {
            let root = try fixture()
            let outcome = await batchFaultServer(root, mode: mode)
            if mode == "wrong-id" {
                guard case .uncertain = outcome else { return XCTFail("Stale reply must be uncertain: \(outcome)") }
            } else { XCTAssertEqual(outcome, .rejected(code: 3, detail: "")) }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("requests")), Data([1, 2]))
        }
    }

    func test_SFTPBatch_CancelWhileAwaitingReply_AcknowledgesFirstThenStops() async throws {
        let root = try fixture(), marker = root.appendingPathComponent("requests")
        let operation = Task { await batchFaultServer(root, mode: "cancel") }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !FileManager.default.fileExists(atPath: marker.path), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        operation.cancel()
        try Data().write(to: root.appendingPathComponent("continue"))
        let outcome = await operation.value
        guard case .uncertain = outcome else { return XCTFail("Already-dispatched cancellation is uncertain: \(outcome)") }
        XCTAssertEqual(try Data(contentsOf: marker), Data([1]), "Cancellation must stop between acknowledged mutations")
    }

    /// The peer stops reading after the handshake. Paths far larger than a pipe
    /// buffer then block the write of the rename request. The write deadline
    /// must end it, and a partly sent mutation counts as uncertain.
    func test_SFTPRename_PeerStopsReadingMutation_WriteDeadlineReportsUncertainty() async {
        let script = #"""
        import signal, struct, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        size = struct.unpack('>I', sys.stdin.buffer.read(4))[0]
        sys.stdin.buffer.read(size)
        number = lambda n: struct.pack('>I', n)
        string = lambda s: number(len(s)) + s
        version = b'\x02' + number(3) + string(b'posix-rename@openssh.com') + string(b'1')
        sys.stdout.buffer.write(number(len(version)) + version)
        sys.stdout.buffer.flush()
        time.sleep(4)
        """#
        let start = Date()
        let result = await SFTPRename.perform(executable: "/usr/bin/python3", arguments: ["-c", script],
                                             source: "/" + String(repeating: "a", count: 120_000),
                                             destination: "/" + String(repeating: "b", count: 120_000),
                                             replacing: true, timeout: 0.5)
        guard case .uncertain = result else { return XCTFail("Partial dispatch must be uncertain, got \(result)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// Python peer for one `posix-rename` request. It reads the request, renames
    /// the fixture paths itself, then answers according to `mode`: `binary`
    /// adds an unknown extension with binary data to the handshake; `lost`
    /// exits without a reply; `wrong-id` answers with id 2; `timeout` answers
    /// only after 10 s.
    private func faultServer(_ mode: String, source: URL, target: URL, timeout: TimeInterval = 5) async -> SFTPRename.Outcome {
        let script = #"""
        import os, struct, sys, time
        number = lambda x: struct.pack('>I', x)
        string = lambda x: number(len(x)) + x
        def read_frame():
            size = sys.stdin.buffer.read(4)
            if len(size) != 4: sys.exit(1)
            return sys.stdin.buffer.read(struct.unpack('>I', size)[0])
        def send(payload):
            sys.stdout.buffer.write(number(len(payload)) + payload)
            sys.stdout.buffer.flush()
        assert read_frame() == b'\x01' + number(3)
        version = b'\x02' + number(3) + string(b'posix-rename@openssh.com') + string(b'1')
        if sys.argv[1] == 'binary': version += string(b'unknown@example.invalid') + string(b'\xff\x00')
        send(version)
        request = read_frame()
        assert request[:5] == b'\xc8' + number(1)
        os.replace(sys.argv[2], sys.argv[3])
        if sys.argv[1] == 'wait-ack':
            while not os.path.exists(sys.argv[3] + '.ack'): time.sleep(0.01)
        if sys.argv[1] == 'lost': sys.exit(0)
        if sys.argv[1] == 'timeout': time.sleep(10)
        request_id = 2 if sys.argv[1] == 'wrong-id' else 1
        send(b'\x65' + number(request_id) + number(0) + string(b'') + string(b''))
        """#
        return await SFTPRename.perform(executable: "/usr/bin/python3",
                                       arguments: ["-c", script, mode, source.path, target.path],
                                       source: source.path, destination: target.path, replacing: true, timeout: timeout)
    }

    func test_CancelAfterSingleMutation_WaitsForTheConfirmedReply() async throws {
        let root = try fixture(), source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try Data("stored".utf8).write(to: source)
        let operation = Task { await faultServer("wait-ack", source: source, target: target) }
        defer { operation.cancel() }
        try await waitForPeer(target)
        operation.cancel()
        try Data().write(to: target.appendingPathExtension("ack"))
        let outcome = await operation.value
        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(try Data(contentsOf: target), Data("stored".utf8))
    }

    func test_SFTPRename_UnknownBinaryExtension_DoesNotPreventAtomicRename() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        let result = await faultServer("binary", source: source, target: target)
        XCTAssertEqual(result, .committed)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
    }

    func test_SFTPRename_LostWrongIDAndTimedOutReplies_AreUncertainEvenAfterCommit() async throws {
        let root = try fixture()
        for mode in ["lost", "wrong-id", "timeout"] {
            let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
            try Data("new".utf8).write(to: source)
            let result = await faultServer(mode, source: source, target: target, timeout: 1)
            guard case .uncertain = result else { return XCTFail("Expected uncertainty for \(mode), got \(result)") }
            XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        }
    }
}
