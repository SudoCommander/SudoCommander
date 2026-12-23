import XCTest
@testable import SudoCommander

/// SSH, SFTP and SMB access without a server:
/// - address parsing (`RemoteLocation`, `SMBLocation`, `SSHConfigParser`) and
///   the remote detection in the path editor;
/// - the listing parser and the ControlMaster socket directory;
/// - the generated commands, checked with a recorder or run against local
///   fixtures;
/// - the recovery alert and the SMB eject timeout.
final class RemoteAccessTests: XCTestCase {
    private let fixtureEndpoint = RemoteEndpoint(hostname: "fixture", user: nil, port: nil)

    @MainActor
    func test_RemoteRecoveryAlert_SupersededOperation_PreservesCurrentStatus() {
        var status = "Current operation is running"
        let alert = AppViewModel.makeWarningAlert("Old upload needs attention", info: "/recovery/old",
                                                status: &status, updateStatus: false)
        XCTAssertEqual(status, "Current operation is running")
        XCTAssertEqual(alert.messageText, "Old upload needs attention")
        XCTAssertEqual(alert.informativeText, "/recovery/old")
    }

    @MainActor
    func test_RemoteRecoveryAlert_CurrentOperation_UpdatesStatusAndRetainsDetails() {
        var status = "Uploading"
        let alert = AppViewModel.makeWarningAlert("Upload needs attention", info: "/recovery/current",
                                                status: &status, updateStatus: true)
        XCTAssertEqual(status, "Upload needs attention")
        XCTAssertEqual(alert.informativeText, "/recovery/current")
    }

    func test_RemoteListing_InvalidUTF8CannotAliasARealReplacementCharacterName() throws {
        let prefix = Data("f\tf\t1\t0\ta".utf8)
        let malformed = prefix + Data([0xFF]) + Data(".txt\0".utf8)
        let valid = prefix + Data("�.txt\0".utf8)

        XCTAssertThrowsError(try RemoteFileService.parseDirectoryListing(
            malformed + valid, host: fixtureEndpoint, path: "/", showHidden: true))
        let validItems = try RemoteFileService.parseDirectoryListing(valid, host: fixtureEndpoint, path: "/", showHidden: true)
        XCTAssertEqual(validItems.map(\.name), ["a�.txt"])
    }

    func test_RemoteListing_UnicodeTabsAndNewlines_PreserveExactFilename() throws {
        let name = "é\tline\nnext.txt"
        let data = Data("f\tf\t12\t1000.5\t\(name)\0".utf8)

        let items = try RemoteFileService.parseDirectoryListing(data, host: fixtureEndpoint, path: "/data", showHidden: true)

        let file = try XCTUnwrap(items.first { !$0.isParentEntry })
        XCTAssertEqual(file.name, name)
        XCTAssertEqual(file.url.path, "/data/" + name)
        XCTAssertEqual(file.size, 12)
    }

    func test_RemoteListing_MalformedOrTruncatedRecords_AreRejected() {
        for record in ["f\tf\t1\t0\t../outside\0", "not a record\0", "f\tf\t1\t0\ttruncated"] {
            XCTAssertThrowsError(try RemoteFileService.parseDirectoryListing(
                Data(record.utf8), host: fixtureEndpoint, path: "/", showHidden: true))
        }
    }

    // MARK: - ControlMaster socket directory

    /// The socket directory is prepared before every ssh or scp run, not once in
    /// `init()`. /tmp is wiped on reboot and swept by the periodic cleaner, and
    /// later connections then failed with "unix_listener: cannot bind to path …".
    func test_PrepareControlDirectory_CreatesMissingDirectoryWith0700() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdir-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertTrue(RemoteFileService.prepareControlDirectory(at: dir))
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        let perms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.uint16Value, 0o700, "ssh rejects group-/world-accessible ControlPath directories")

        // Idempotent: a second call on the existing directory still succeeds.
        XCTAssertTrue(RemoteFileService.prepareControlDirectory(at: dir))
    }

    func test_PrepareControlDirectory_TightensLoosePermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertTrue(RemoteFileService.prepareControlDirectory(at: dir))
        let perms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.uint16Value, 0o700, "overly permissive rights must be tightened")
    }

    func test_PrepareControlDirectory_RejectsSymlinkAndFile() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // /tmp is world-writable with the sticky bit. A planted symlink must
        // never be written through: it would redirect the socket elsewhere.
        let target = base.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertFalse(RemoteFileService.prepareControlDirectory(at: link),
                       "A symlink must not be accepted as the ControlPath directory")

        // A regular file occupying the path is refused as well.
        let file = base.appendingPathComponent("plain")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(RemoteFileService.prepareControlDirectory(at: file))
    }

    // MARK: - SSHConfigParser

    func test_SSHConfig_ParsesHostAliases() {
        let cfg = """
        # Comment
        Host myserver
            HostName 1.2.3.4
            User user

        Host work laptop
            HostName example.com
        """
        XCTAssertEqual(SSHConfigParser.parse(cfg), ["myserver", "work", "laptop"])
    }

    func test_SSHConfig_SkipsWildcardsAndNegations() {
        let cfg = "Host *\n  ForwardAgent yes\nHost *.internal\nHost !bad real\n"
        XCTAssertEqual(SSHConfigParser.parse(cfg), ["real"])
    }

    func test_SSHConfig_Dedupes() {
        let cfg = "Host a\nHost a\nHost b\n"
        XCTAssertEqual(SSHConfigParser.parse(cfg), ["a", "b"])
    }

    /// ssh_config allows "=" between keyword and arguments. "Host=a" was
    /// skipped, and "Host = a" listed "=" as an alias.
    func test_SSHConfig_AcceptsEqualsSeparator() {
        let cfg = "Host=alpha\nHost = beta gamma\nHost\t=\tdelta\n"
        XCTAssertEqual(SSHConfigParser.parse(cfg), ["alpha", "beta", "gamma", "delta"])
    }

    // MARK: - RemoteLocation: URL construction

    func test_RemoteEndpoint_ExplicitPort_SurvivesNavigationRoundTrip() throws {
        let original = try XCTUnwrap(URL(string: "sftp://alice@fixture.example:2222/home/alice"))
        let target = try XCTUnwrap(RemoteLocation.endpoint(for: original))
        let parent = try XCTUnwrap(RemoteLocation.url(host: target, path: "/home"))
        XCTAssertEqual(parent.port, 2222)
        XCTAssertEqual(parent.user, "alice")
        XCTAssertEqual(parent.host, "fixture.example")
    }

    func test_RemoteEndpoint_DifferentPorts_AreDifferentServers() throws {
        let first = try XCTUnwrap(URL(string: "sftp://fixture.example:2222/data"))
        let second = try XCTUnwrap(URL(string: "sftp://fixture.example:2223/data"))
        XCTAssertNotEqual(RemoteLocation.endpoint(for: first), RemoteLocation.endpoint(for: second))
        XCTAssertTrue(RemoteLocation.displayLabel(for: first).contains(":2222"))
        XCTAssertFalse(RemoteLocation.sameDirectory(first, second))
        XCTAssertTrue(RemoteLocation.sameDirectory(first, first))
        XCTAssertFalse(RemoteLocation.sameDirectory(first, URL(fileURLWithPath: "/data")))
        let invalid = try XCTUnwrap(URL(string: "sftp://fixture.example:0/data"))
        XCTAssertFalse(RemoteLocation.sameDirectory(invalid, invalid))
    }

    func test_RemoteEndpoint_IPv6AndAlias_DefaultsArePreserved() throws {
        let url = try XCTUnwrap(URL(string: "sftp://alice@[::1]:2200/a%20b"))
        let endpoint = try XCTUnwrap(RemoteLocation.endpoint(for: url))
        XCTAssertEqual(endpoint.sshTarget, "alice@::1")
        XCTAssertEqual(endpoint.scpTarget, "alice@[::1]")
        XCTAssertEqual(RemoteLocation.url(host: endpoint, path: "/next")?.port, 2200)
        let alias = try XCTUnwrap(RemoteLocation.url(host: "work-alias", path: ""))
        XCTAssertEqual(RemoteLocation.endpoint(for: alias)?.portOptions, [])
        XCTAssertEqual(RemoteLocation.endpoint(for: alias)?.hostname, "work-alias")
    }

    func test_RemoteEndpoint_InvalidPortsOptionsAndCredentials_AreRejected() throws {
        for text in ["sftp://fixture:0/a", "sftp://fixture:65536/a", "sftp://-bad/a",
                     "sftp://alice:password@fixture/a", "sftp://fixture/a?query", "sftp://fixture/a#fragment"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertNil(RemoteLocation.endpoint(for: url), text)
            XCTAssertNil(RemoteLocation.parseUserInput(text), text)
        }
    }

    private struct Invocation: Sendable { let executable: String; let arguments: [String] }

    /// Records each command and answers like a server: `pwd` gives the home
    /// folder, a `find -printf` listing gives one file, `test -e` and the
    /// upload-target check (exit 23) report nothing there, and the prepare
    /// script prints "new". Every other command succeeds without output.
    private actor CommandRecorder {
        var invocations: [Invocation] = []
        func run(_ executable: String, _ arguments: [String]) -> (Int32, Data, Data) {
            invocations.append(Invocation(executable: executable, arguments: arguments))
            if arguments.last == "pwd" { return (0, Data("/home/alice\n".utf8), Data()) }
            if arguments.last?.contains("-printf") == true { return (0, Data("f\tf\t1\t0\tfile.txt\0".utf8), Data()) }
            if arguments.last?.hasPrefix("test -e") == true { return (1, Data(), Data()) }
            if arguments.last?.hasPrefix("if [ -d") == true { return (23, Data(), Data()) }
            if arguments.last?.contains("ready=yes") == true { return (0, Data("new".utf8), Data()) }
            return (0, Data(), Data())
        }
    }

    private func remoteFixture(_ url: URL) -> FileItem {
        FileItem(id: url.absoluteString, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                 kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
    }

    func test_RemoteDownload_MixedEndpoints_RejectsBeforeAnyTransfer() async throws {
        let recorder = CommandRecorder()
        let service = RemoteFileService(commandRunner: { await recorder.run($0, $1) })
        let first = remoteFixture(URL(string: "sftp://alice@fixture.example:2222/data/a.txt")!)
        let second = remoteFixture(URL(string: "sftp://alice@other.example:2222/data/b.txt")!)

        do {
            _ = try await service.download(items: [first, second],
                                           toLocalDirectory: FileManager.default.temporaryDirectory, progress: nil)
            XCTFail("Mixed hosts must never be fetched through the first endpoint")
        } catch is RemoteOperationError {
            // Rejected at the batch boundary, before an SCP command runs.
        }
        let invocations = await recorder.invocations
        XCTAssertTrue(invocations.isEmpty)
    }

    /// Models `scp -r -- host:path localDir`: writes the remote basename into
    /// the local directory. `failing` names write partial data and exit 1,
    /// like an interrupted transfer that leaves its output behind.
    private static func fakeSCP(contents: [String: String], failing: Set<String> = [])
        -> RemoteFileService.CommandRunner {
        return { _, arguments in
            guard let localPath = arguments.last, let source = arguments.dropLast().last else { return (0, Data(), Data()) }
            let name = (source as NSString).lastPathComponent
            let target = URL(fileURLWithPath: localPath).appendingPathComponent(name)
            try Data((contents[name] ?? "").utf8).write(to: target)
            return failing.contains(name) ? (1, Data(), Data("connection lost".utf8)) : (0, Data(), Data())
        }
    }

    private func downloadedFiles(under directory: URL) -> [String: String] {
        var files: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if let data = try? Data(contentsOf: url) { files[url.path] = String(bytes: data, encoding: .utf8) }
        }
        return files
    }

    func test_RemoteDownload_CaseOnlyNames_KeepBothContents() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("dl-case-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        let service = RemoteFileService(commandRunner: Self.fakeSCP(contents: ["Readme": "lower", "README": "upper"]))
        let lower = remoteFixture(URL(string: "sftp://alice@fixture.example/data/Readme")!)
        let upper = remoteFixture(URL(string: "sftp://alice@fixture.example/data/README")!)

        _ = try await service.download(items: [lower, upper], toLocalDirectory: local, progress: nil)

        XCTAssertEqual(Set(downloadedFiles(under: local).values), ["lower", "upper"])
    }

    func test_RemoteDownload_FailedTransfer_LeavesNoPartialOutput() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("dl-partial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        let service = RemoteFileService(commandRunner: Self.fakeSCP(
            contents: ["a.txt": "complete", "b.txt": "trunc"], failing: ["b.txt"]))
        let items = ["a.txt", "b.txt"].map { remoteFixture(URL(string: "sftp://alice@fixture.example/data/\($0)")!) }

        let result = try await service.download(items: items, toLocalDirectory: local, progress: nil)

        XCTAssertEqual(Array(downloadedFiles(under: local).values), ["complete"],
                       "an interrupted transfer must not leave importable partial data")
        XCTAssertEqual(result.downloaded.map(\.lastPathComponent), ["a.txt"])
        XCTAssertEqual(result.failures.count, 1)
    }

    @MainActor
    func test_RemoteEditor_WithoutAVerifiedTargetShowsTextButCannotWriteTheLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("edit-link-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "edit-link-fixture-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let tabs = PanelTabsPersistence(defaults: defaults)
        let model = AppViewModel(testingLeft: PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: tabs),
                                 right: PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: tabs))
        let url = try XCTUnwrap(URL(string: "sftp://fixture.invalid/docs/alias.txt"))
        let item = FileItem(id: url.absoluteString, url: url, name: "alias.txt", displayName: "alias.txt", kind: .symbolicLink,
                            size: nil, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
        model.remotePreviewDownloader = { _, directory in
            let copy = directory.appendingPathComponent("alias.txt")
            try Data("some text".utf8).write(to: copy)
            return copy
        }
        model.openRemoteFile(item, editable: true)
        await model.remotePreviewTask?.value
        let request = try XCTUnwrap(model.sourceViewerRequest)
        defer { if let dir = request.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        XCTAssertEqual(try String(contentsOf: request.url, encoding: .utf8), "some text")
        XCTAssertFalse(request.editable)
        XCTAssertNil(request.remoteDestination)

        // A link and its physical target may have different names. Do not grant writes if
        // the link moved during the file download, even when the other file has the same length.
        let entry = "1:7:3:4:777:5:23.0:25.0", stamp = "1:9:3:4:644:9:23.0:25.0"
        for changed in [false, true] {
            model.sourceViewerRequest = nil
            var didDownload = false
            model.remoteEditorInspector = { selected in
                let path = didDownload && changed ? "/docs/another.txt" : "/docs/actual.txt"
                let fields = ["link", path, entry, stamp, ""]
                return try RemoteEditorBinding.decode(Data(fields.joined(separator: "\0").utf8), selectedURL: selected)
            }
            model.remotePreviewDownloader = { source, directory in
                XCTAssertEqual(source.name, "actual.txt")
                XCTAssertEqual(source.kind, .regularFile)
                didDownload = true
                let copy = directory.appendingPathComponent(source.name)
                try Data("some text".utf8).write(to: copy)
                return copy
            }
            model.openRemoteFile(item, editable: true)
            await model.remotePreviewTask?.value
            let open = try XCTUnwrap(model.sourceViewerRequest)
            defer { if let dir = open.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
            XCTAssertEqual(open.displayName, "alias.txt")
            XCTAssertEqual(open.editable, !changed)
            XCTAssertEqual(open.remoteDestination, changed ? nil : url)
            XCTAssertEqual(open.readOnlyReason != nil, changed)
        }
    }

    @MainActor
    func test_RemotePreview_StaleListingCannotDownloadOrOpenADirectoryTree() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("preview-kind-\(UUID())")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: local) }
        let item = remoteFixture(try XCTUnwrap(URL(string: "sftp://fixture.invalid/data/was.txt")))
        let service = RemoteFileService(commandRunner: { executable, arguments in
            XCTAssertEqual(executable, "/usr/bin/scp")
            XCTAssertFalse(arguments.contains("-r"), "every preview, including a stale listing, is file-only")
            let slot = URL(fileURLWithPath: try XCTUnwrap(arguments.last), isDirectory: true)
            guard slot.deletingLastPathComponent().standardizedFileURL.path == local.standardizedFileURL.path else {
                throw CocoaError(.fileWriteNoPermission)
            }
            // Even a transport that reports success with the wrong object cannot hand it to Quick Look.
            try FileManager.default.createDirectory(at: slot.appendingPathComponent("was.txt"), withIntermediateDirectories: false)
            return (0, Data(), Data())
        })
        do {
            _ = try await AppViewModel.downloadRemotePreview(item: item, toDirectory: local, using: service)
            XCTFail("a folder is not preview content")
        } catch is RemoteOperationError { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: local.path).isEmpty)
    }

    @MainActor
    func test_RemotePreview_DownloadViaSlotLayout_OpensEditorAndInspector() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rpv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "RemotePreviewTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        let service = RemoteFileService(commandRunner: Self.fakeSCP(contents: ["notes.txt": "hello remote"]))
        app.remotePreviewDownloader = { item, directory in
            try await AppViewModel.downloadRemotePreview(item: item, toDirectory: directory, using: service)
        }
        let item = remoteFixture(URL(string: "sftp://alice@fixture.example/data/notes.txt")!)
        app.remoteEditorInspector = { url in
            let stamp = "1:2:3:4:644:12:123.5:100.0"
            let fields = ["file", "/data/notes.txt", stamp, stamp, ""]
            return try RemoteEditorBinding.decode(Data(fields.joined(separator: "\0").utf8), selectedURL: url)
        }
        app.openRemoteFile(item, editable: true)
        await app.remotePreviewTask?.value
        let editRequest = try XCTUnwrap(app.sourceViewerRequest)
        addTeardownBlock {
            if let dir = editRequest.tempDirectory { try? FileManager.default.removeItem(at: dir) }
        }
        XCTAssertTrue(editRequest.editable)
        XCTAssertEqual(editRequest.remoteDestination, item.url)
        XCTAssertEqual(editRequest.url.lastPathComponent, "notes.txt")
        XCTAssertEqual(try String(contentsOf: editRequest.url, encoding: .utf8), "hello remote")

        app.sourceViewerRequest = nil
        app.openRemoteFileInInspector(item)
        await app.remotePreviewTask?.value
        let inspectRequest = try XCTUnwrap(app.inspectorRequest)
        addTeardownBlock {
            if let dir = inspectRequest.tempDirectory { try? FileManager.default.removeItem(at: dir) }
        }
        XCTAssertEqual(inspectRequest.url.lastPathComponent, "notes.txt")
        XCTAssertEqual(try String(contentsOf: inspectRequest.url, encoding: .utf8), "hello remote")
    }

    @MainActor
    func test_RemotePreview_FailedDownload_ThrowsActualFailureInsteadOfFileNotFound() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("rpv-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        let service = RemoteFileService(commandRunner: Self.fakeSCP(
            contents: ["broken.txt": "partial"], failing: ["broken.txt"]))
        let item = remoteFixture(URL(string: "sftp://alice@fixture.example/data/broken.txt")!)

        do {
            _ = try await AppViewModel.downloadRemotePreview(item: item, toDirectory: local, using: service)
            XCTFail("a failing SCP download must throw its real error")
        } catch let error as RemoteOperationError {
            XCTAssertTrue(error.message.contains("connection lost"), error.message)
        }
        XCTAssertTrue(downloadedFiles(under: local).isEmpty)
    }

    func test_RemoteTransport_AllCommandsCarryExplicitPortAndListingsRetainIt() async throws {
        let endpoint = RemoteEndpoint(hostname: "fixture.example", user: "alice", port: 2222)
        let recorder = CommandRecorder()
        let service = RemoteFileService(commandRunner: { await recorder.run($0, $1) },
                                        renameRunner: { _, _, _, _ in .committed },
                                        publicationRunner: { _, _ in .committed })
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("endpoint-test-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }

        _ = try await service.resolveHome(host: endpoint)
        let items = try await service.listDirectory(host: endpoint, path: "/data", showHidden: true)
        XCTAssertTrue(items.allSatisfy { $0.url.port == 2222 })
        _ = try await service.download(items: items, toLocalDirectory: local.deletingLastPathComponent(), progress: nil)
        _ = try await service.upload(items: [remoteFixture(local)], toHost: endpoint, remoteDirectory: "/data", progress: nil)
        try await service.uploadFile(localURL: local, toHost: endpoint, remotePath: "/data/file.txt")
        try await service.makeDirectory(host: endpoint, path: "/new")
        try await service.ensureDirectory(host: endpoint, path: "/data")
        try await service.rename(host: endpoint, fromPath: "/old", toPath: "/new")
        _ = try await service.move(items: items, toHost: endpoint, remoteDirectory: "/elsewhere", progress: nil)
        _ = try await service.delete(items: items, host: endpoint)
        _ = try await service.remoteExists(host: endpoint, path: "/absent")
        _ = try await service.freeRemotePath(host: endpoint, dir: "/data", name: "file.txt")

        let invocations = await recorder.invocations
        // All ssh and scp commands of the calls above; a command added to one
        // of them changes the count.
        XCTAssertEqual(invocations.count, 20)
        for invocation in invocations {
            XCTAssertTrue(invocation.arguments.contains("Port=2222"), "\(invocation)")
            let separator = try XCTUnwrap(invocation.arguments.firstIndex(of: "--"))
            if invocation.executable == "/usr/bin/ssh" {
                XCTAssertEqual(invocation.arguments[separator + 1], "alice@fixture.example")
            } else {
                XCTAssertTrue(invocation.arguments.contains { $0.hasPrefix("alice@fixture.example:/") })
            }
        }
    }

    func test_RemoteTransport_IPv6_ScpSeparatesPortAndEscapesDownloadGlobOnly() async throws {
        let endpoint = RemoteEndpoint(hostname: "::1", user: "alice", port: 2200)
        let recorder = CommandRecorder()
        let service = RemoteFileService(commandRunner: { await recorder.run($0, $1) },
                                        renameRunner: { _, _, _, _ in .committed })
        let url = try XCTUnwrap(RemoteLocation.url(host: endpoint, path: "/data/log[1].txt"))
        _ = try await service.download(items: [remoteFixture(url)],
                                       toLocalDirectory: FileManager.default.temporaryDirectory, progress: nil)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("ipv6-upload-\(UUID().uuidString)")
        try Data("x".utf8).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        try await service.uploadFile(localURL: local,
                                     toHost: endpoint, remotePath: "/data/log[1].txt")

        let invocations = await recorder.invocations
        XCTAssertTrue(invocations[0].arguments.contains("alice@[::1]:/data/log\\[1].txt"))
        XCTAssertTrue(invocations[0].arguments.contains("-p"), "downloads keep the server's modification time")
        let upload = try XCTUnwrap(invocations.last { $0.executable == "/usr/bin/scp" })
        XCTAssertFalse(upload.arguments.contains("-p"),
                       "no -p for uploads: it would give the staged file the local mode bits; finalization sets the time")
        XCTAssertTrue(upload.arguments.contains { $0.hasPrefix("alice@[::1]:/data/.sudocommander-write-") })
        XCTAssertTrue(invocations.allSatisfy { $0.arguments.contains("Port=2200") })
    }

    @MainActor
    func test_RemoteAddress_PathEditorRoundTrip_PreservesPortAndIPv6() throws {
        for text in ["sftp://alice@fixture.example:2222/data", "sftp://alice@[::1]:2200/a%20b",
                     "sftp://fixture.invalid:2222/a@b/a%2540c"] {
            let original = try XCTUnwrap(URL(string: text))
            let edited = PathBreadcrumb.editablePath(for: original)
            let result = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: edited))
            XCTAssertEqual(RemoteLocation.endpoint(for: result), RemoteLocation.endpoint(for: original))
            XCTAssertEqual(result.path, original.path)
        }
    }

    func test_RemoteHostKeyHint_UsesPortOptionAndQuotedTarget() async throws {
        let service = RemoteFileService(commandRunner: { _, _ in (255, Data(), Data("Host key verification failed".utf8)) })
        let endpoint = RemoteEndpoint(hostname: "::1", user: "alice", port: 2200)
        do {
            _ = try await service.resolveHome(host: endpoint)
            XCTFail("Expected host-key error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ssh -p 2200 'alice@::1'"), error.localizedDescription)
        }
    }

    /// Runs only the generated shell fragment, against this test's disposable
    /// local fixture. It never launches ssh or scp and never reads the user's
    /// SSH configuration.
    private static func runFixtureShell(_ executable: String, _ arguments: [String]) throws -> (Int32, Data, Data) {
        guard executable == "/usr/bin/ssh", let command = arguments.last else { throw CocoaError(.fileReadUnknown) }
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, Data(), stderr)
    }

    func test_RemoteExists_DanglingLink_IsAConflict() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-exists-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "absent")
        let service = RemoteFileService(commandRunner: { try Self.runFixtureShell($0, $1) })

        let exists = try await service.remoteExists(host: fixtureEndpoint, path: link.path)

        XCTAssertTrue(exists)
    }

    func test_RemoteRename_DanglingLink_KeepsBothEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source 'file.txt")
        let link = directory.appendingPathComponent("dangling 'link")
        try Data("keep source".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "absent")
        let service = RemoteFileService(commandRunner: { try Self.runFixtureShell($0, $1) })

        do {
            try await service.rename(host: fixtureEndpoint, fromPath: source.path, toPath: link.path)
            XCTFail("A dangling destination link must stop the rename")
        } catch is RemoteOperationError {
            // Expected conflict.
        }

        XCTAssertEqual(try Data(contentsOf: source), Data("keep source".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "absent")
    }

    func test_RemoteURL_HostAndPath() {
        let u = RemoteLocation.url(host: "myserver", path: "/home/user")
        XCTAssertEqual(u?.scheme, "sftp")
        XCTAssertEqual(u?.host, "myserver")
        XCTAssertEqual(u?.path, "/home/user")
        XCTAssertEqual(RemoteLocation.endpoint(for: u!)?.sshTarget, "myserver")
    }

    func test_RemoteURL_UserAtHost() {
        let u = RemoteLocation.url(host: "user@1.2.3.4", path: "/srv")!
        XCTAssertEqual(u.user, "user")
        XCTAssertEqual(u.host, "1.2.3.4")
        XCTAssertEqual(RemoteLocation.endpoint(for: u)?.sshTarget, "user@1.2.3.4")
        XCTAssertEqual(RemoteLocation.remotePath(for: u), "/srv")
    }

    func test_RemoteURL_EmptyPath_StaysEmpty() {
        let u = RemoteLocation.url(host: "myserver", path: "")!
        XCTAssertEqual(u.path, "")
        XCTAssertTrue(RemoteLocation.isRemote(u))
    }

    func test_RemoteURL_DisplayLabel() {
        let u = RemoteLocation.url(host: "myserver", path: "/var/log")!
        XCTAssertEqual(RemoteLocation.displayLabel(for: u), "myserver:/var/log")
        let home = RemoteLocation.url(host: "myserver", path: "")!
        XCTAssertEqual(RemoteLocation.displayLabel(for: home), "myserver:~")
    }

    // MARK: - RemoteLocation: input detection

    func test_ParseUserInput_RemoteForms() {
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:/home/user")?.host, "myserver")
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:/home/user")?.path, "/home/user")
        let userForm = RemoteLocation.parseUserInput("user@host.de:/srv")
        XCTAssertEqual(userForm?.user, "user")
        XCTAssertEqual(userForm?.host, "host.de")
        // Only host with a colon, empty path → empty path (home marker).
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:")?.path, "")
        // URLComponents encodes the shell-home marker as /~/…; openRemote
        // expands it after resolving the actual remote home directory.
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:~/Documents")?.path, "/~/Documents")
        // Explicit sftp URL.
        XCTAssertEqual(RemoteLocation.parseUserInput("sftp://myserver/x")?.host, "myserver")
    }

    func test_RemoteTildePathExpandsAgainstResolvedHome() {
        XCTAssertEqual(
            RemoteLocation.expandingTildePath("/~/Documents", remoteHome: "/Users/alice"),
            "/Users/alice/Documents"
        )
        XCTAssertEqual(
            RemoteLocation.expandingTildePath("/~", remoteHome: "/home/alice"),
            "/home/alice"
        )
        XCTAssertEqual(
            RemoteLocation.expandingTildePath("/srv/data", remoteHome: "/home/alice"),
            "/srv/data"
        )
    }

    func test_ParseUserInput_LocalPathsAreNotRemote() {
        XCTAssertNil(RemoteLocation.parseUserInput("/Users/me/Documents"))
        XCTAssertNil(RemoteLocation.parseUserInput("~/Downloads"))
        XCTAssertNil(RemoteLocation.parseUserInput("Documents"))   // no ":"
        XCTAssertNil(RemoteLocation.parseUserInput(""))
        XCTAssertNil(RemoteLocation.parseUserInput(":/foo"))        // empty host
    }

    /// Inputs that must not become a remote address: ssh options, Windows drive
    /// letters and relative paths.
    func test_ParseUserInput_RejectsInjectionAndDriveAndRelative() {
        // Leading "-" → would be interpreted as an ssh option (injection).
        XCTAssertNil(RemoteLocation.parseUserInput("-oProxyCommand=evil:/x"))
        // Windows drives (a single letter before ":").
        XCTAssertNil(RemoteLocation.parseUserInput("C:\\Users\\foo"))
        XCTAssertNil(RemoteLocation.parseUserInput("C:/Users"))
        // Local folder with colon + relative "path" → not remote.
        XCTAssertNil(RemoteLocation.parseUserInput("folder:note"))
        // Legitimate remote forms stay valid.
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:/srv")?.host, "myserver")
        XCTAssertEqual(RemoteLocation.parseUserInput("myserver:")?.host, "myserver")
    }

    // MARK: - parentPath

    func test_ParentPath() {
        XCTAssertEqual(RemoteFileService.parentPath("/home/user/data"), "/home/user")
        XCTAssertEqual(RemoteFileService.parentPath("/home"), "/")
        XCTAssertEqual(RemoteFileService.parentPath("/"), "/")
        XCTAssertEqual(RemoteFileService.parentPath("/home/user/"), "/home")
    }

    // MARK: - Path editor detects remote

    func test_ResolveTargetURL_RemoteAddress_ReturnsSftpURL() {
        let u = PathBreadcrumb.resolveTargetURL(rawPath: "myserver:/home/user")
        XCTAssertEqual(u?.scheme, "sftp")
        XCTAssertEqual(u?.host, "myserver")
        XCTAssertEqual(u?.path, "/home/user")
    }

    func test_ResolveTargetURL_ShellQuoteEscapesSingleQuotes() {
        XCTAssertEqual(RemoteLocation.shellQuote("a'b"), "'a'\\''b'")
        XCTAssertEqual(RemoteLocation.shellQuote("/safe/path"), "'/safe/path'")
    }

    // MARK: - Mutation-path safety

    func test_IsSafeMutationPath_AcceptsNormalAbsolutePaths() {
        XCTAssertTrue(RemoteFileService.isSafeMutationPath("/home/user/file.txt"))
        XCTAssertTrue(RemoteFileService.isSafeMutationPath("/home/user/folder with spaces"))
        XCTAssertTrue(RemoteFileService.isSafeMutationPath("/srv/it's a test"))
        XCTAssertTrue(RemoteFileService.isSafeMutationPath("/a"))
    }

    func test_IsSafeMutationPath_RejectsDangerousPaths() {
        XCTAssertFalse(RemoteFileService.isSafeMutationPath(""))          // empty
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("/"))         // root
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("relative/x")) // not absolute
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("/a/../b"))   // .. component
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("/a/./b"))    // .-component
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("/.."))       // only ..
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("//"))        // only slashes
        XCTAssertFalse(RemoteFileService.isSafeMutationPath("/safe\0different"))
    }

    // MARK: - SMB address detection (network drives)

    func test_SMB_ParsesExplicitAndImplicitForms() {
        // smb://host
        let a = SMBLocation.parseInput("smb://192.168.178.78")
        XCTAssertEqual(a?.scheme, "smb")
        XCTAssertEqual(a?.host, "192.168.178.78")
        XCTAssertEqual(a?.path, "")
        // smb://host/share
        let b = SMBLocation.parseInput("smb://192.168.178.78/Team_Share")
        XCTAssertEqual(b?.host, "192.168.178.78")
        XCTAssertEqual(b?.path, "/Team_Share")
        // //host/share (UNC)
        XCTAssertEqual(SMBLocation.parseInput("//192.168.178.78/share")?.absoluteString,
                       "smb://192.168.178.78/share")
        // bare IPv4
        XCTAssertEqual(SMBLocation.parseInput("192.168.178.78")?.absoluteString,
                       "smb://192.168.178.78")
        // user@host
        let c = SMBLocation.parseInput("smb://me@nas/share")
        XCTAssertEqual(c?.user, "me")
        XCTAssertEqual(c?.host, "nas")
        // Spaces in the share are percent-encoded
        let d = SMBLocation.parseInput("smb://nas/MacBook Exchange")
        XCTAssertEqual(d?.path, "/MacBook Exchange")
        XCTAssertTrue(d?.absoluteString.contains("MacBook%20Exchange") ?? false)
    }

    func test_SMB_RejectsNonSMB() {
        XCTAssertNil(SMBLocation.parseInput(""))
        XCTAssertNil(SMBLocation.parseInput("myserver"))        // bare hostname → SSH alias, not SMB
        XCTAssertNil(SMBLocation.parseInput("myserver:/srv"))   // SSH (colon path)
        XCTAssertNil(SMBLocation.parseInput("192.168.178.78:"))// SSH to IP (colon)
        XCTAssertNil(SMBLocation.parseInput("/Users/foo"))     // local path
        XCTAssertNil(SMBLocation.parseInput("~/Documents"))    // local path
    }

    func test_SMB_DisambiguationVsSSH() {
        // Bare IP: SMB yes, SSH (RemoteLocation) no.
        XCTAssertNotNil(SMBLocation.parseInput("192.168.178.78"))
        XCTAssertNil(RemoteLocation.parseUserInput("192.168.178.78"))
        // host:/path: SSH yes, SMB no.
        XCTAssertNil(SMBLocation.parseInput("192.168.178.78:/srv"))
        XCTAssertNotNil(RemoteLocation.parseUserInput("192.168.178.78:/srv"))
    }

    // MARK: - A password typed into the address

    func test_StrippingPassword_RemovesThePasswordFromEveryAddressForm() {
        let cases: [(typed: String, expected: String)] = [
            ("smb://user:secret@nas/share", "smb://user@nas/share"),
            ("smb://user:se#cret@nas/share", "smb://user@nas/share"),   // URLComponents cannot parse this one
            ("smb://user:se/cret@nas/share", "smb://user@nas/share"),
            ("smb://user:se@cret@nas/share", "smb://user@nas/share"),
            ("//user:secret@nas/share", "//user@nas/share"),
            ("sftp://alice:secret@fixture/a", "sftp://alice@fixture/a"),
            ("user:secret@host", "user@host"),                           // read as scheme "user" by URLComponents
            ("user:secret@host:/srv", "user@host:/srv"),
            // No password: unchanged.
            ("myserver", "myserver"),
            ("user@host", "user@host"),
            ("user@host:/srv/data", "user@host:/srv/data"),
            ("user@host:/srv/a@b", "user@host:/srv/a@b"),
            ("nas:/volume1/@eaDir", "nas:/volume1/@eaDir"),
            ("nas:~/@work", "nas:~/@work"),
            ("smb://me@nas:445/share", "smb://me@nas:445/share"),
            ("smb://nas/share", "smb://nas/share"),
            ("//nas/share", "//nas/share"),
            ("user@[::1]:/srv", "user@[::1]:/srv")
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(RemoteLocation.strippingPassword(from: typed), expected, typed)
        }
    }

    /// An "@" in the path and a port are not credentials. Stripping from the
    /// first colon to the last "@" of the whole address turned
    /// "sftp://server:2222/home/a@backup" into "sftp://server@backup": the
    /// connection went to the host "backup".
    func test_StrippingPassword_LeavesPortsAndPathsAlone() {
        let cases: [(typed: String, expected: String)] = [
            ("sftp://server:2222/home/a@backup", "sftp://server:2222/home/a@backup"),
            ("sftp://user@server:2222/home/a@backup", "sftp://user@server:2222/home/a@backup"),
            ("sftp://[::1]/srv/a@b", "sftp://[::1]/srv/a@b"),
            ("sftp://[::1]:2222/srv/a@b", "sftp://[::1]:2222/srv/a@b"),
            ("smb://nas/share:x/a@b", "smb://nas/share:x/a@b"),
            ("server:2222", "server:2222"),
            // Credentials and an "@" in the path: only the password goes.
            ("sftp://user:pw@host/srv/a@b", "sftp://user@host/srv/a@b"),
            ("sftp://user:p@ss@host:22/srv/a@b", "sftp://user@host:22/srv/a@b"),
            ("sftp://user:pw@[::1]:22/x", "sftp://user@[::1]:22/x"),
            ("user:p@ss@host:/srv/a@b", "user@host:/srv/a@b"),
            // Ambiguous, read by the URL rule: the host "user" with port 123.
            ("sftp://user:123/x@host", "sftp://user:123/x@host")
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(RemoteLocation.strippingPassword(from: typed), expected, typed)
        }
        // The stripped address still names the server that was typed.
        let url = RemoteLocation.parseUserInput(RemoteLocation.strippingPassword(from: "sftp://server:2222/home/a@backup"))
        let endpoint = url.flatMap(RemoteLocation.endpoint(for:))
        XCTAssertEqual(endpoint?.hostname, "server")
        XCTAssertEqual(endpoint?.port, 2222)
        XCTAssertEqual(url?.path, "/home/a@backup")
    }

    func test_RememberLastAddress_StoresNoPassword() throws {
        let suite = "RemoteAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        for typed in ["smb://user:secret@nas/share", "user:secret@host", "smb://user:se#cret@nas/share"] {
            ConnectServerSheet.rememberLastAddress(typed, in: defaults)
            let stored = try XCTUnwrap(defaults.string(forKey: ConnectServerSheet.lastAddressKey))
            XCTAssertFalse(stored.contains("secret") || stored.contains("cret"), "\(typed) stored as \(stored)")
        }
    }

    func test_RememberLastAddress_AmbiguousCredentialsAreNotStoredButHomePathsWork() throws {
        let suite = "address-fixture-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for raw in ["reader:~TEST_MARKER@fixture", "reader:/TEST_MARKER@fixture"] {
            ConnectServerSheet.rememberLastAddress(raw, in: defaults)
            XCTAssertFalse((defaults.string(forKey: ConnectServerSheet.lastAddressKey) ?? "").contains("TEST_MARKER"))
        }
        for valid in ["fixture", "fixture:~/Documents"] {
            ConnectServerSheet.rememberLastAddress(valid, in: defaults)
            XCTAssertEqual(defaults.string(forKey: ConnectServerSheet.lastAddressKey), valid)
        }
        defaults.set("reader:/TEST_MARKER@fixture", forKey: ConnectServerSheet.lastAddressKey)
        XCTAssertEqual(ConnectServerSheet.lastAddress(in: defaults), "")
        XCTAssertNil(defaults.string(forKey: ConnectServerSheet.lastAddressKey))
        defaults.set("reader:~TEST_MARKER@fixture", forKey: ConnectServerSheet.lastAddressKey)
        XCTAssertEqual(ConnectServerSheet.lastAddress(in: defaults), "reader@fixture")
        XCTAssertEqual(defaults.string(forKey: ConnectServerSheet.lastAddressKey), "reader@fixture")
        XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: "reader:/TEST_MARKER@fixture"))
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: "fixture:~/Documents")?.host, "fixture")
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: "sftp://reader@fixture:2222/data/a@b")?.path, "/data/a@b")
    }

    func test_AddressRouting_NonSSHAndUnsupportedSMB_DoNotBecomeSSHHosts() {
        for raw in ["https://fixture.invalid/share", "smb://fixture.invalid:4555/share"] {
            XCTAssertNil(RemoteLocation.parseUserInput(raw))
            XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: raw))
        }
    }

    func test_UNC_AuthorityIsCleanedEvenWhenTheShareSubpathContainsASchemeDelimiter() throws {
        let suite = "unc-fixture-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let raw = "//reader:TEST_MARKER@fixture.invalid/share/notes://archive"
        let safe = "//reader@fixture.invalid/share/notes://archive"
        defaults.set(raw, forKey: ConnectServerSheet.lastAddressKey)
        XCTAssertEqual(ConnectServerSheet.lastAddress(in: defaults), safe)
        XCTAssertEqual(defaults.string(forKey: ConnectServerSheet.lastAddressKey), safe)
        let resolved = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: raw))
        XCTAssertEqual(resolved.user, "reader")
        XCTAssertEqual(resolved.host, "fixture.invalid")
        XCTAssertFalse(resolved.absoluteString.contains("TEST_MARKER"))
        XCTAssertNil(SMBLocation.parseInput(raw), "the raw SMB parser may not treat credentials as a username")
    }

    func test_ConnectionInput_AmbiguousSubpathMustNotChangeTheHost() throws {
        let suite = "ambiguous-route-fixture-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for raw in ["fixture:docs/note@other.invalid", "fixture:~reader/note@other.invalid",
                    "//fixture:12/note@other.invalid/share", "sftp://fixture:2222/note@other.invalid"] {
            XCTAssertNil(RemoteLocation.connectionInput(raw), "do not reinterpret a folder's at-sign as the server")
            XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: raw))
            defaults.set(raw, forKey: ConnectServerSheet.lastAddressKey)
            XCTAssertEqual(ConnectServerSheet.lastAddress(in: defaults), "")
            XCTAssertNil(defaults.string(forKey: ConnectServerSheet.lastAddressKey))
        }
        XCTAssertEqual(RemoteLocation.connectionInput("reader@fixture:~/note@other.invalid"), "reader@fixture:~/note@other.invalid")
    }

    func test_SMB_StrippedAddress_HasNoPasswordInTheUserField() {
        let url = SMBLocation.parseInput(RemoteLocation.strippingPassword(from: "smb://user:secret@nas/share"))
        XCTAssertEqual(url?.user, "user")
        XCTAssertEqual(url?.absoluteString, "smb://user@nas/share")
    }

    func test_SMB_RejectsMultipleAt() {
        // Multiple "@" must not bypass the host whitelist.
        XCTAssertNil(SMBLocation.parseInput("smb://a@b@evilhost/share"))
        // Exactly one "@" stays valid.
        XCTAssertEqual(SMBLocation.parseInput("smb://me@nas/share")?.host, "nas")
    }

    func test_ResolveTargetURL_SMBForms() {
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: "smb://192.168.178.78/x")?.scheme, "smb")
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: "192.168.178.78")?.scheme, "smb")
        // IP WITH a colon path stays SSH (sftp), not SMB.
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: "192.168.178.78:/srv")?.scheme, "sftp")
    }

    func test_IsBareIPv4() {
        XCTAssertTrue(SMBLocation.isBareIPv4("192.168.178.78"))
        XCTAssertTrue(SMBLocation.isBareIPv4("0.0.0.0"))
        XCTAssertTrue(SMBLocation.isBareIPv4("255.255.255.255"))
        XCTAssertFalse(SMBLocation.isBareIPv4("256.1.1.1"))   // > 255
        XCTAssertFalse(SMBLocation.isBareIPv4("1.2.3"))       // too few
        XCTAssertFalse(SMBLocation.isBareIPv4("1.2.3.4.5"))   // too many
        XCTAssertFalse(SMBLocation.isBareIPv4("a.b.c.d"))     // not numeric
    }
}


// MARK: - Glob escaping of scp download sources

extension RemoteAccessTests {
    func test_ScpGlobEscape_EscapesMetacharacters() {
        XCTAssertEqual(RemoteLocation.scpGlobEscape("/a/log[1].txt"), "/a/log\\[1].txt")
        XCTAssertEqual(RemoteLocation.scpGlobEscape("/a/b*c?d"), "/a/b\\*c\\?d")
        // Backslash first, then metas — no double-escaping of the added ones.
        XCTAssertEqual(RemoteLocation.scpGlobEscape("/a/x\\y[z]"), "/a/x\\\\y\\[z]")
    }

    func test_ScpGlobEscape_PlainPathUnchanged() {
        XCTAssertEqual(RemoteLocation.scpGlobEscape("/plain/path/file.txt"), "/plain/path/file.txt")
        XCTAssertEqual(RemoteLocation.scpGlobEscape("/with space/résumé.txt"), "/with space/résumé.txt")
    }
}


// MARK: - ControlMaster directory, further cases

extension RemoteAccessTests {
    func test_PrepareControlDirectory_CreatesFreshWith0700() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(RemoteFileService.prepareControlDirectory(at: dir))
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.uint16Value, 0o700)
    }

    func test_PrepareControlDirectory_RejectsPlantedSymlink() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertFalse(RemoteFileService.prepareControlDirectory(at: link),
                       "a planted symlink must never be accepted as the socket directory")
    }

    // MARK: - Eject timeout

    /// The eject timeout returns although the operation ignores cancellation,
    /// as the bridged unmount call does. A task group waited for it instead.
    func test_WithTimeout_ReturnsWhileTheOperationIgnoresCancellation() async {
        let started = Date()
        do {
            try await SMBMountService.withTimeout(.milliseconds(200), timeoutError: SMBMountError(message: "timeout")) {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() }
                }
            }
            XCTFail("the timeout must throw")
        } catch let error as SMBMountError {
            XCTAssertEqual(error.message, "timeout")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "the caller is released at the timeout")
    }

    /// Before the timeout, the operation's own result arrives unchanged.
    func test_WithTimeout_PassesSuccessAndErrorsThrough() async throws {
        try await SMBMountService.withTimeout(.seconds(5), timeoutError: SMBMountError(message: "timeout")) {}
        do {
            try await SMBMountService.withTimeout(.seconds(5), timeoutError: SMBMountError(message: "timeout")) {
                throw CocoaError(.fileNoSuchFile)
            }
            XCTFail("the operation's error must arrive")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileNoSuchFile)
        }
    }

    func test_SSHConfig_ParsesCRLFLineEndings() {
        let cfg = "Host alpha\r\n  HostName 10.0.0.1\r\nHost beta gamma\r\n"
        XCTAssertEqual(SSHConfigParser.parse(cfg), ["alpha", "beta", "gamma"])
    }

    @MainActor
    func test_StrippingPassword_SlashAfterColon_AndPathEditorSMBPassword() {
        XCTAssertEqual(RemoteLocation.strippingPassword(from: "smb://alice:/secret@nas/share"), "smb://alice@nas/share")
        XCTAssertEqual(RemoteLocation.strippingPassword(from: "sftp://alice:/secret@host/dir"), "sftp://alice@host/dir")
        XCTAssertEqual(RemoteLocation.strippingPassword(from: "//alice:/secret@nas/share"), "//alice@nas/share")
        let resolved = PathBreadcrumb.resolveTargetURL(rawPath: "smb://alice:secret@nas/share")
        XCTAssertEqual(resolved?.absoluteString, "smb://alice@nas/share")
        let upperSFTP = RemoteLocation.parseUserInput("SFTP://alice@fixture.example/data")
        XCTAssertEqual(upperSFTP?.scheme, "sftp")
        XCTAssertEqual(upperSFTP?.host, "fixture.example")
    }

    func test_SMBMountService_ResolveSubpath_PreservesSubfolderAndRejectsDotDot() {
        let vol = URL(fileURLWithPath: "/Volumes/share")
        let sub = URL(string: "smb://nas/share/projects/2026")!
        XCTAssertEqual(
            SMBMountService.resolveSubpath(on: vol, for: sub, isDirectory: { _ in true }),
            URL(fileURLWithPath: "/Volumes/share/projects/2026"))
        let traversal = URL(string: "smb://nas/share/../etc")!
        XCTAssertEqual(
            SMBMountService.resolveSubpath(on: vol, for: traversal, isDirectory: { _ in true }),
            vol)
    }

    func test_SMBMountService_SubpathMustBeADirectory() throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: volume) }
        let directory = volume.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: volume.appendingPathComponent("file"))
        let share = try XCTUnwrap(URL(string: "smb://fixture.invalid/share"))
        for (name, expected) in [("folder", directory), ("file", volume), ("missing", volume)] {
            XCTAssertEqual(SMBMountService.resolveSubpath(on: volume, for: share.appendingPathComponent(name)).path, expected.path)
        }
    }

    func test_SMBSubpath_FollowsDirectoryLinksOnlyInsideTheShare() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("share-fixture-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let mount = root.appendingPathComponent("share")
        let inside = mount.appendingPathComponent("folder")
        let outside = root.appendingPathComponent("share-other")
        for directory in [inside, outside] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        try fm.createSymbolicLink(at: mount.appendingPathComponent("internal"), withDestinationURL: inside)
        try fm.createSymbolicLink(at: mount.appendingPathComponent("external"), withDestinationURL: outside)
        let share = try XCTUnwrap(URL(string: "smb://fixture.invalid/share"))
        for (name, expected) in [("internal", inside), ("external", mount)] {
            let result = SMBMountService.resolveSubpath(on: mount, for: share.appendingPathComponent(name))
            XCTAssertEqual(result.resolvingSymlinksInPath().path, expected.resolvingSymlinksInPath().path)
        }
    }

    @MainActor
    func test_RemotePreview_SymlinkToOversizedFile_RefusesBeforeSCP() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("rpv-sym-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        var scpRan = false
        let service = RemoteFileService(commandRunner: { executable, _ in
            if executable == "/usr/bin/scp" { scpRan = true }
            return (0, Data("31457280\n".utf8), Data())   // 30 MB > 25 MB cap
        })
        let url = URL(string: "sftp://alice@fixture.example/data/big-link")!
        let symlinkItem = FileItem(
            id: url.absoluteString, url: url, name: "big-link", displayName: "big-link",
            kind: .symbolicLink, size: nil, modificationDate: nil,
            typeDescription: "Alias", isHidden: false, isDirectoryLike: false)
        do {
            _ = try await AppViewModel.downloadRemotePreview(item: symlinkItem, toDirectory: local, using: service)
            XCTFail("symlink pointing to >25 MB file must be refused before scp")
        } catch is RemoteOperationError {
            XCTAssertFalse(scpRan, "scp must not run when target exceeds preview limit")
        }
    }
}
