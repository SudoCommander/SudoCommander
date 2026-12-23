import Darwin
import XCTest
@testable import SudoCommander

final class CopilotInventoryTests: XCTestCase {
    private let files = FileManager.default
    private var root: URL!
    private var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var destination: URL { root.appendingPathComponent("Other", isDirectory: true) }

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("Inventory-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try files.removeItem(at: root) }
    }

    private func request(_ scope: CopilotInventoryScope = .active, recursive: Bool = false,
                         selection: [FileItem] = []) -> CopilotInventoryRequest {
        CopilotInventoryRequest(source: source, destination: scope == .both ? destination : nil,
                                scope: scope, recursive: recursive, selection: selection)
    }

    @discardableResult
    private func write(_ name: String, in directory: URL, text: String = "") throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try Data(text.utf8).write(to: url)
        return url
    }

    func test_SafeNames_FilterCredentialsBackupsInvisibleAndNonComponentNames() {
        for name in [".env", ".hidden", "a/b", "a\\b", "..", " test", "test.", "line\u{2028}break",
                     "report\u{202E}txt", "foo~1.txt", "~$document.docx", "SSH_HOST_ed25519_key", "id_rsa.pub",
                     "id_ed25519", "Private_Key.old", "private-key.csv", "service.PEM.bak", "backup.kdbx.zip", "credentials",
                     "Konto.Passwort.txt", "My API Key.txt", "accessToken.json", "wallet.keychain-db", "sk-fake.txt",
                     "avatar.icloud", "image.jpg.gpg", "private.enc", "ｓｅｃｒｅｔ.pdf", "link.webloc", "link.alias.bak"] {
            XCTAssertFalse(CopilotInventoryScanner.allowedName(name), name)
        }
        for name in ["Archiv 2026", "Rechnung-ÄÖÜ.pdf", "Apfel 🍎.png", "one.txt", "Notizen", "April_03.xlsx", "alias.txt"] {
            XCTAssertTrue(CopilotInventoryScanner.allowedName(name), name)
        }
    }

    func test_ActiveAndFolder_UseMetadataNotContentsAndReportOmissions() async throws {
        let note = try write("Visible.txt", in: source, text: "PRIVATE_BODY")
        let folder = source.appendingPathComponent("Photos", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("photo.PNG", in: folder, text: "PRIVATE_IMAGE")
        try write("id_ecdsa", in: source)
        try write("hidden.env.bak", in: source)
        try write(".other", in: source)
        let flat = try await CopilotInventoryScanner.scan(request())
        XCTAssertEqual(flat.entries.map(\.relativePath), ["Photos", "Visible.txt"])
        XCTAssertEqual(flat.entries.map(\.size), [0, 12])
        XCTAssertEqual(flat.entries.last?.stamp, try CopilotInventoryScanner.validate(note))
        XCTAssertEqual(flat.skipped, 3)
        XCTAssertFalse(flat.truncated)
        let summary = CopilotInventoryScanner.summary(flat)
        XCTAssertTrue(summary.contains("TXT"))
        XCTAssertTrue(summary.contains("Visible.txt"))
        for secret in ["PRIVATE_BODY", "PRIVATE_IMAGE", root.path, "id_ecdsa", "hidden.env.bak", ".other"] {
            XCTAssertFalse(summary.contains(secret))
        }
        let selected = CopilotInventoryRequest(source: folder, destination: nil, scope: .folder, recursive: false, selection: [])
        let child = try await CopilotInventoryScanner.scan(selected)
        XCTAssertEqual(child.entries.map(\.relativePath), ["photo.PNG"])
        XCTAssertEqual(child.entries.map(\.id), [1])
    }

    func test_Selection_RejectsReplacedDeletedOrForeignRowsAndLimitsTraversalToMarkedChildren() async throws {
        let visible = try write("selected.txt", in: source)
        let changed = try write("changed.txt", in: source)
        let removed = try write("removed.txt", in: source)
        try write("not marked.txt", in: source)
        try write("foreign.txt", in: destination)
        try write("foreign.txt", in: source)
        let folder = source.appendingPathComponent("Chosen", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("child.md", in: folder)
        let listed = try await DirectoryLister().list(url: source, showHidden: false)
        let other = try await DirectoryLister().list(url: destination, showHidden: false)
        let selection = listed.filter { ["selected.txt", "changed.txt", "removed.txt", "Chosen"].contains($0.name) }
            + other.filter { $0.name == "foreign.txt" }
        XCTAssertEqual(selection.count, 5)
        XCTAssertTrue(selection.allSatisfy { $0.listedInode != nil })
        try files.moveItem(at: changed, to: root.appendingPathComponent("original.txt"))
        try write("changed.txt", in: source)
        try files.removeItem(at: removed)
        let flat = try await CopilotInventoryScanner.scan(request(.selection, selection: selection))
        XCTAssertEqual(flat.entries.map(\.relativePath), ["Chosen", "selected.txt"])
        XCTAssertEqual(flat.entries.last?.stamp, try CopilotFileStamp(visible))
        XCTAssertEqual(flat.skipped, 3)
        let deep = try await CopilotInventoryScanner.scan(request(.selection, recursive: true, selection: selection))
        XCTAssertEqual(deep.entries.map(\.relativePath), ["Chosen", "Chosen/child.md", "selected.txt"])
    }

    func test_Selection_MissingListedInodeCannotAuthorizeReplacementsOrTheirChildren() async throws {
        let file = try write("note.txt", in: source, text: "old")
        try write("kept.txt", in: source)
        let folder = source.appendingPathComponent("Chosen", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let listed = try await DirectoryLister().list(url: source, showHidden: false)
        let kept = try XCTUnwrap(listed.first { $0.name == "kept.txt" })
        var note = try XCTUnwrap(listed.first { $0.name == "note.txt" })
        var chosen = try XCTUnwrap(listed.first { $0.name == "Chosen" })
        note.listedInode = nil
        chosen.listedInode = nil

        try files.moveItem(at: file, to: root.appendingPathComponent("original.txt"))
        try files.moveItem(at: folder, to: root.appendingPathComponent("Original", isDirectory: true))
        try write("note.txt", in: source, text: "new")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("other.txt", in: folder)
        let query = request(.selection, recursive: true, selection: [kept, note, chosen])
        let inventory = try await CopilotInventoryScanner.scan(query)
        XCTAssertEqual(inventory.entries.map(\.relativePath), ["kept.txt"])
        XCTAssertEqual(inventory.skipped, 2)
    }

    func test_Both_InterleavesSidesAndRecursiveChildrenWithinEntryLimitAndUsesStableIDs() async throws {
        for directory in [source, destination] {
            let nested = directory.appendingPathComponent("Nested", isDirectory: true)
            try files.createDirectory(at: nested, withIntermediateDirectories: false)
            for index in 0..<132 {
                try write("top\(index).pdf", in: directory)
                try write("child\(index).txt", in: nested)
            }
        }
        let query = request(.both, recursive: true)
        let first = try await CopilotInventoryScanner.scan(query)
        let second = try await CopilotInventoryScanner.scan(query)
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.truncated)
        XCTAssertEqual(first.entries.map(\.id), Array(1...250))
        XCTAssertEqual(first.entries.filter(\.isTarget).count, 125)
        for side in [true, false] {
            let entries = first.entries.filter { $0.isTarget == side }
            XCTAssertTrue(entries.contains { $0.relativePath.hasPrefix("Nested/child") })
            XCTAssertTrue(entries.contains { $0.relativePath.hasPrefix("top") })
            XCTAssertEqual(entries.first?.relativePath, "Nested")
            XCTAssertTrue(entries.first?.isDirectory == true)
        }
    }

    func test_ModelProjection_AccountsForUTF16AndFormattingWithoutExposingAbsolutePaths() async throws {
        let prefix = String(repeating: "🍎", count: 52)
        for index in 0..<200 {
            try write("\(prefix)\(index).txt", in: source)
        }
        let partial = try await CopilotInventoryScanner.scan(request())
        XCTAssertTrue(partial.truncated)
        XCTAssertGreaterThan(partial.entries.count, 0)
        XCTAssertLessThan(partial.entries.count, 200)
        let rows = try partial.entries.map { try $0.modelRow() }
        let projection = "[" + rows.joined(separator: ",") + "]"
        XCTAssertLessThanOrEqual(projection.utf16.count, 24_000)
        XCTAssertLessThanOrEqual(partial.entries.reduce(2) { $0 + 48 + $1.relativePath.utf16.count }, 24_000)
        XCTAssertFalse(projection.contains(root.path))
        XCTAssertFalse(projection.contains(root.lastPathComponent))
    }

    func test_Scan_InspectionBudgetAppliesEvenIfEveryRowIsExcluded() async throws {
        try write(".sensitive", in: source)
        let listing = try await DirectoryLister().list(url: source, showHidden: true)
        let hidden = try XCTUnwrap(listing.first { $0.name == ".sensitive" })
        let selection = Array(repeating: hidden, count: 4_097)
        let partial = try await CopilotInventoryScanner.scan(request(.selection, selection: selection))
        XCTAssertTrue(partial.entries.isEmpty)
        XCTAssertTrue(partial.truncated)
        XCTAssertEqual(partial.skipped, 4_096)
    }

    func test_Privacy_SkipsSymlinksFinderHiddenFlagsPackagesAndSensitiveAncestors() async throws {
        try write("kept.txt", in: source)
        let hidden = try write("finderFlag.txt", in: source)
        XCTAssertEqual(chflags(hidden.path, UInt32(UF_HIDDEN)), 0)
        try write("outside.txt", in: destination)
        let link = source.appendingPathComponent("Redirect")
        try files.createSymbolicLink(at: link, withDestinationURL: destination)
        for name in ["Secret Documents", "Container.app", ".private"] {
            let folder = source.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            let inside = try write("private.txt", in: folder)
            XCTAssertThrowsError(try CopilotInventoryScanner.validate(inside))
        }
        let inventory = try await CopilotInventoryScanner.scan(request(recursive: true))
        XCTAssertEqual(inventory.entries.map(\.relativePath), ["kept.txt"])
        XCTAssertEqual(inventory.skipped, 5)
        XCTAssertThrowsError(try CopilotInventoryScanner.validate(link))
        XCTAssertThrowsError(try CopilotInventoryScanner.validate(link.appendingPathComponent("outside.txt")))
        XCTAssertThrowsError(try CopilotInventoryScanner.validate(hidden))
    }

    func test_Scan_RefusesUnsupportedRequestsAndHonorsCancellation() async throws {
        let nonlocal = try XCTUnwrap(URL(string: "archive://synthetic/folder"))
        for query in [
            request(.selection),
            CopilotInventoryRequest(source: nonlocal, destination: nil, scope: .active, recursive: false, selection: []),
            CopilotInventoryRequest(source: source, destination: source, scope: .both, recursive: true, selection: []),
            CopilotInventoryRequest(source: source, destination: destination, scope: .active, recursive: true, selection: [])
        ] {
            do {
                _ = try await CopilotInventoryScanner.scan(query)
                XCTFail("Invalid request should have been rejected")
            } catch { XCTAssertFalse(error is CancellationError) }
        }
        let query = request(.both, recursive: true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CopilotInventoryScanner.scan(query)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled scan must not supply a list for approval")
        } catch is CancellationError {}
    }

    func test_Rescan_ChangedFileWithSameSizeAndNameInvalidatesPriorApproval() async throws {
        let old = try write("same.txt", in: source, text: "1234")
        let query = request()
        let first = try await CopilotInventoryScanner.scan(query)
        try Data("5678".utf8).write(to: old, options: .atomic)
        let second = try await CopilotInventoryScanner.scan(query)
        XCTAssertEqual(first.entries.map(\.relativePath), second.entries.map(\.relativePath))
        XCTAssertEqual(first.entries.map(\.size), second.entries.map(\.size))
        XCTAssertNotEqual(first.entries.first?.stamp, second.entries.first?.stamp)
        XCTAssertNotEqual(first, second)
    }
}

/// A mounted exFAT root can have a different Foundation file identifier
/// than its POSIX inode. Test reading and publishing independently.
final class CopilotExFATTests: XCTestCase {
    private let files = FileManager.default
    private let payload = Data("original".utf8)
    private var mount: URL!
    private var folder: URL!
    private var file: URL!

    override func setUpWithError() throws {
        mount = try TestDiskVolume.archiveExFAT(for: self)
        folder = mount.appendingPathComponent("Source", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        file = folder.appendingPathComponent("Readme.txt")
        try payload.write(to: file, options: .withoutOverwriting)
    }

    /// Probe only this disposable image. A future driver may support the
    /// syscall, in which case normal exclusive publication must still work.
    private func supportsExclusiveRename() throws -> Bool {
        let first = mount.appendingPathComponent("probe")
        let second = mount.appendingPathComponent("renamed")
        try payload.write(to: first, options: .withoutOverwriting)
        if renamex_np(first.path, second.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let failure = errno
        guard failure == ENOTSUP || failure == EINVAL else { throw POSIXFileSystemError(code: failure, message: "Probe") }
        return false
    }

    private func localFolder() throws -> URL {
        let destination = files.temporaryDirectory.appendingPathComponent("Output-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: destination) }
        return destination
    }

    /// Ask the filesystem independently of the scanner. Some exFAT drivers
    /// return a placeholder inode for a newly created file, even after close.
    private func inode(_ url: URL) throws -> ino_t {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        return info.st_ino
    }

    /// FileManager hides AppleDouble sidecars. The scanner accounts for
    /// every on-disk entry, including sidecars created by the current driver.
    private func directoryIDs() throws -> [String: ino_t] {
        guard let stream = opendir(folder.path) else { throw CocoaError(.fileReadUnknown) }
        defer { closedir(stream) }
        var ids: [String: ino_t] = [:]
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw CocoaError(.fileReadUnknown) }
                return ids
            }
            let name = try withUnsafeBytes(of: &item.pointee.d_name) {
                try XCTUnwrap(String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8))
            }
            if name != "." && name != ".." { ids[name] = item.pointee.d_ino }
        }
    }

    func test_InventoryValidatesMountAndAllowsCopyToAnotherVolume() async throws {
        let destination = try localFolder()
        let empty = folder.appendingPathComponent("Empty.txt")
        try Data().write(to: empty, options: .withoutOverwriting)
        try payload.write(to: folder.appendingPathComponent("private.pem"), options: .withoutOverwriting)
        XCTAssertEqual(try CopilotInventoryScanner.validate(mount), try CopilotFileStamp(mount))
        XCTAssertThrowsError(try CopilotInventoryScanner.validate(folder.appendingPathComponent("private.pem")))
        let candidates: [URL] = [empty, file]
        let ids = try directoryIDs()
        XCTAssertNotNil(ids["private.pem"])
        let eligible = try candidates.filter { candidate in
            let listed = try XCTUnwrap(ids[candidate.lastPathComponent])
            let actual = try inode(candidate)
            let identifier = try URL(fileURLWithPath: candidate.path).resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier
            print("CI exFAT \(candidate.lastPathComponent) stat=\(actual) listed=\(listed) Foundation=\(String(describing: identifier))")
            return actual != .max && actual == listed && actual == identifier
        }
        let request = CopilotInventoryRequest(source: folder, destination: destination, scope: .both, recursive: false, selection: [])
        let inventory = try await CopilotInventoryScanner.scan(request)
        XCTAssertFalse(inventory.truncated)
        XCTAssertEqual(inventory.entries.map(\.relativePath), eligible.map(\.lastPathComponent))
        XCTAssertEqual(inventory.skipped, ids.count - eligible.count)
        XCTAssertEqual(inventory.entries.map(\.stamp), try eligible.map { try CopilotFileStamp($0) })
        let missing = CopilotPlanStep(kind: .copy, ids: [inventory.entries.count + 1], isTarget: true, folder: "", name: "")
        do {
            _ = try await CopilotPlanEngine.prepare([missing], in: inventory)
            XCTFail("An unlisted ID must never reach approval")
        } catch {
            let key = "Invalid plan. Use listed file IDs, new folder names and unchanged file extensions."
            XCTAssertEqual(error.localizedDescription, Bundle(for: AppViewModel.self).localizedString(forKey: key, value: nil, table: nil))
        }
        if !eligible.isEmpty {
            let step = CopilotPlanStep(kind: .copy, ids: inventory.entries.map(\.id), isTarget: true, folder: "", name: "")
            let plan = try await CopilotPlanEngine.prepare([step], in: inventory)
            let result = await CopilotPlanEngine.run(plan) { _ in }
            XCTAssertEqual(result.completed, plan.changes, result.message)
            for url in eligible {
                let copy = destination.appendingPathComponent(url.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: url))
            }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path).sorted(), eligible.map(\.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: file), payload)
        XCTAssertEqual(try Data(contentsOf: empty), Data())
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("private.pem")), payload)
    }

    func test_PlanChecksAllDestinationsBeforeApproval() async throws {
        let supported = try supportsExclusiveRename()
        let other = try localFolder()
        // Use a file on the local test volume so a missing exFAT file ID
        // cannot prevent this test from reaching the second destination.
        let source = other.appendingPathComponent("Input.txt")
        try payload.write(to: source, options: .withoutOverwriting)
        let request = CopilotInventoryRequest(source: other, destination: folder, scope: .both, recursive: false, selection: [])
        let inventory = try await CopilotInventoryScanner.scan(request)
        let entry = try XCTUnwrap(inventory.entries.first { !$0.isTarget && $0.relativePath == "Input.txt" })
        let steps: [CopilotPlanStep] = [
            .init(kind: .createFolder, ids: [], isTarget: false, folder: "", name: "Output"),
            .init(kind: .copy, ids: [entry.id], isTarget: true, folder: "", name: "")
        ]
        let first = try await CopilotPlanEngine.prepare([steps[0]], in: inventory)
        XCTAssertEqual(first.changes.count, 1)
        do {
            let plan = try await CopilotPlanEngine.prepare(steps, in: inventory)
            XCTAssertTrue(supported, "A plan without exclusive publication must not reach approval")
            XCTAssertEqual(plan.changes.count, 2)
        } catch {
            XCTAssertFalse(supported)
            XCTAssertTrue(error.localizedDescription.contains("APFS"), error.localizedDescription)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: other.path), ["Input.txt"])
        XCTAssertEqual(try Data(contentsOf: source), payload)
        try assertUnchanged()
    }

    func test_ReportChecksDestinationBeforeStaging() async throws {
        let supported = try supportsExclusiveRename()
        let report = CopilotDocumentReport(question: "Summary",
            sources: [.init(id: 1, fileID: 1, name: "Readme.txt", location: "1", text: "original")],
            findings: [.init(id: 1, title: "Title", summary: "Text", audience: "", objectives: "", sourceIDs: [1])])
        for ext in ["md", "docx", "xlsx"] {
            let url = folder.appendingPathComponent("Output." + ext)
            do {
                try await CopilotReportExport.write(report, to: url) { _ in
                    XCTAssertTrue(supported, "Unsupported exports must not create temporary files")
                }
                XCTAssertTrue(supported)
                XCTAssertFalse(try Data(contentsOf: url).isEmpty)
            } catch {
                XCTAssertFalse(supported)
                XCTAssertTrue(error.localizedDescription.contains("APFS"), error.localizedDescription)
                try assertUnchanged()
            }
        }
    }

    @MainActor
    func test_BatchRenameChecksVolumeBeforeEnablingRename() async throws {
        let supported = try supportsExclusiveRename()
        // A directory has its own identity even when a file on the same
        // volume cannot be bound to the row in the panel.
        let subfolder = folder.appendingPathComponent("Photos", isDirectory: true)
        try files.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let suite = "CopilotExFAT-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: store)
        let left = PanelViewModel(side: .left, fallbackURL: folder, showHidden: false, persistence: persistence)
        let other = mount.appendingPathComponent("Other", isDirectory: true)
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        let right = PanelViewModel(side: .right, fallbackURL: other, showHidden: false, persistence: persistence)
        let model = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        model.activate(.left)
        let row = try XCTUnwrap(left.items.first { $0.name == "Readme.txt" })
        let directory = try XCTUnwrap(left.items.first { $0.name == "Photos" })
        let actual = try inode(file)
        let includeFile = actual != .max && row.listedInode == actual
        if !includeFile {
            left.selection = [row.id]
            let refused = await CopilotActions.prepare(.multiRename, argument: "", in: model, direct: false)
            guard case .blocked(let reason) = refused else { return XCTFail("Unverified file reached the rename preview") }
            XCTAssertEqual(reason, CopilotRenameRequest.stale.localizedDescription)
            XCTAssertNil(model.copilotRenameRequest)
        }
        left.selection = includeFile ? [row.id, directory.id] : [directory.id]
        let result = await CopilotActions.prepare(.multiRename, argument: "", in: model, direct: false)
        guard case .ready(let preview) = result else { return XCTFail("No rename preview") }
        _ = try await CopilotActions.execute(preview, in: model)
        let request = try XCTUnwrap(model.copilotRenameRequest)
        defer { model.copilotRenameRequest = nil }
        let rule = CopilotRenameRule(prefix: "X_")
        do {
            let count = try await request.validate(rule)
            XCTAssertTrue(supported)
            XCTAssertEqual(count, includeFile ? 2 : 1)
        } catch {
            XCTAssertFalse(supported)
            XCTAssertTrue(error.localizedDescription.contains("APFS"), error.localizedDescription)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(), ["Photos", "Readme.txt"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: subfolder.path), [])
        XCTAssertEqual(try Data(contentsOf: file), payload)
    }

    private func assertUnchanged() throws {
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["Readme.txt"])
        XCTAssertEqual(try Data(contentsOf: file), payload)
    }
}
