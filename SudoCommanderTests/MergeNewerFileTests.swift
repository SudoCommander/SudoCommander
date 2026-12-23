import XCTest
@testable import SudoCommander

/// A folder merge asks with the file conflict dialog before it replaces a newer
/// destination file. Older destination files are replaced without a question,
/// as the merge dialog says.
final class MergeNewerFileTests: XCTestCase {

    private var sourceDir: URL!
    private var destDir: URL!
    private let service = FileOperationService()

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MergeNewer-\(UUID().uuidString)")
        sourceDir = root.appendingPathComponent("src")
        destDir = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    }

    /// The names the resolver was asked about, in order (the resolver runs on the main actor).
    private final class Questions: @unchecked Sendable {
        var names: [String] = []
    }

    /// Progress snapshots in arrival order (the callback runs on the main actor).
    private final class ProgressLog: @unchecked Sendable {
        var events: [OperationProgress] = []
    }

    private func write(_ text: String, to url: URL, modified: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// src/Project with older.txt and sub/newer.txt; dst/Project with the same names.
    /// In dst, older.txt is an hour older and sub/newer.txt an hour newer than in src.
    private func makeProjects() throws -> (source: URL, destination: URL) {
        let now = Date()
        let source = sourceDir.appendingPathComponent("Project")
        let destination = destDir.appendingPathComponent("Project")
        try write("src-older", to: source.appendingPathComponent("older.txt"), modified: now)
        try write("src-newer", to: source.appendingPathComponent("sub/newer.txt"), modified: now)
        try write("dst-older", to: destination.appendingPathComponent("older.txt"), modified: now.addingTimeInterval(-3600))
        try write("dst-newer", to: destination.appendingPathComponent("sub/newer.txt"), modified: now.addingTimeInterval(3600))
        return (source, destination)
    }

    /// Merges the folder ("Project" → overwrite) and answers every file question with `answer`.
    private func resolver(_ questions: Questions, answer: FileOperationConflictDecision?) -> FileOperationService.ConflictResolver {
        { source, _ in
            questions.names.append(source.lastPathComponent)
            if source.lastPathComponent == "Project" {
                return FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
            }
            return answer
        }
    }

    func test_MergeCopy_AsksOnlyForTheNewerFile_SkipKeepsIt() async throws {
        let (source, destination) = try makeProjects()
        let questions = Questions()
        let skip = FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(questions, answer: skip))
        XCTAssertEqual(questions.names, ["Project", "newer.txt"], "the older destination file is replaced without a question")
        XCTAssertEqual(try read(destination.appendingPathComponent("older.txt")), "src-older")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
    }

    func test_MergeCopy_NewerFile_RenameKeepsBoth() async throws {
        let (source, destination) = try makeProjects()
        let rename = FileOperationConflictDecision(resolution: .rename, applyToAll: false)
        _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(Questions(), answer: rename))
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer 2.txt")), "src-newer")
    }

    /// "Keep both" takes its free name exclusively when it publishes the copy. A file
    /// another program created under that name during the copy stays, and the copy
    /// moves on to the next free name. A replacing promote used to send that file
    /// to the Trash without a question.
    func test_MergeCopy_RenameTargetTakenDuringCopy_KeepsThatFileAndUsesTheNextName() async throws {
        let (source, destination) = try makeProjects()
        let foreign = destination.appendingPathComponent("sub/newer 2.txt")
        let rename = FileOperationConflictDecision(resolution: .rename, applyToAll: false)
        _ = try await service.copy(urls: [source], to: destDir, progress: { snapshot in
            // First progress of the renamed file: its free name is chosen, the copy is not published yet.
            guard snapshot.itemName.hasSuffix("sub/newer.txt"),
                  !FileManager.default.fileExists(atPath: foreign.path) else { return }
            FileManager.default.createFile(atPath: foreign.path, contents: Data("foreign".utf8))
        }, conflictResolver: resolver(Questions(), answer: rename))

        XCTAssertEqual(try read(foreign), "foreign", "the file created meanwhile is not replaced")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer 3.txt")), "src-newer")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
        let staging = try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("sub").path)
            .filter { $0.hasPrefix(".sudocommander-inprogress-") }
        XCTAssertEqual(staging, [])
    }

    /// The kept copy's name keeps the Unicode form of its source. A
    /// name taken from a URL is decomposed: next to a precomposed "Ä.txt" the copy
    /// was stored as "A" + U+0308 " 2.txt".
    func test_MergeCopy_RenameNewerFile_KeepsThePrecomposedName() async throws {
        let name = "\u{00C4}.txt"
        let source = sourceDir.appendingPathComponent("Project")
        let destination = destDir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try POSIXFileSystem.createFile(in: source, name: name, contents: Data("src".utf8))
        try POSIXFileSystem.createFile(in: destination, name: name, contents: Data("dst".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                              ofItemAtPath: destination.appendingPathComponent(name).path)
        let rename = FileOperationConflictDecision(resolution: .rename, applyToAll: false)

        _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(Questions(), answer: rename))

        let stored = POSIXFileSystem.storedNames(in: destination)
        let kept = try XCTUnwrap(stored["\u{00C4} 2.txt"], "the copy is kept next to the newer file: \(stored.keys)")
        XCTAssertEqual(kept.unicodeScalars.map(\.value), "\u{00C4} 2.txt".unicodeScalars.map(\.value),
                       "stored precomposed, like its source")
        XCTAssertEqual(try read(destination.appendingPathComponent("\u{00C4} 2.txt")), "src")
        XCTAssertEqual(try read(destination.appendingPathComponent(name)), "dst")
    }

    /// The pre-walk counts a newer destination file's source, so keeping the
    /// newer file (Skip) must report its bytes as processed — otherwise the
    /// progress bar of such a merge never reaches 100 %.
    func test_MergeCopy_SkippedNewerFile_ProgressReachesTotal() async throws {
        let (source, _) = try makeProjects()    // older.txt replaced (9 bytes), sub/newer.txt skipped (9 bytes)
        let log = ProgressLog()
        let skip = FileOperationConflictDecision(resolution: .skip, applyToAll: false)

        _ = try await service.copy(urls: [source], to: destDir, progress: { log.events.append($0) },
                                   conflictResolver: resolver(Questions(), answer: skip))

        let done = log.events.map(\.bytesDone)
        XCTAssertEqual(done, done.sorted(), "progress never runs backwards: \(done)")
        let last = try XCTUnwrap(log.events.last)
        XCTAssertEqual(last.bytesTotal, 18)
        XCTAssertEqual(last.bytesDone, 18, "the skipped file's bytes count as processed: \(done)")
    }

    func test_MergeCopy_NewerFile_OverwriteReplacesIt() async throws {
        let (source, destination) = try makeProjects()
        let overwrite = FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(Questions(), answer: overwrite))
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "src-newer")
    }

    func test_MergeCopy_ApplyToAll_AnswersTheRemainingNewerFiles() async throws {
        let (source, destination) = try makeProjects()
        try write("src-second", to: source.appendingPathComponent("sub/second.txt"), modified: Date())
        try write("dst-second", to: destination.appendingPathComponent("sub/second.txt"), modified: Date().addingTimeInterval(3600))
        let questions = Questions()
        let skipAll = FileOperationConflictDecision(resolution: .skip, applyToAll: true)
        _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(questions, answer: skipAll))
        XCTAssertEqual(questions.names.count, 2, "folder + one newer file; the second newer file follows the answer")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/second.txt")), "dst-second")
    }

    func test_MergeCopy_CancelAtTheNewerFile_StopsAndKeepsIt() async throws {
        let (source, destination) = try makeProjects()
        do {
            _ = try await service.copy(urls: [source], to: destDir, conflictResolver: resolver(Questions(), answer: nil))
            XCTFail("cancel must stop the operation")
        } catch is CancellationError {}
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
    }

    func test_MergeMove_NewerFile_SkipLeavesItInTheSource() async throws {
        let (source, destination) = try makeProjects()
        let skip = FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        _ = try await service.move(urls: [source], to: destDir, conflictResolver: resolver(Questions(), answer: skip))
        XCTAssertEqual(try read(destination.appendingPathComponent("older.txt")), "src-older")
        XCTAssertEqual(try read(destination.appendingPathComponent("sub/newer.txt")), "dst-newer")
        XCTAssertEqual(try read(source.appendingPathComponent("sub/newer.txt")), "src-newer",
                       "the skipped file stays in the source, which is therefore kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("older.txt").path))
    }

    func test_NewerTolerance_IgnoresTwoSecondSteps() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(FileOperationService.isNewer(base.addingTimeInterval(2), than: base), "FAT stores two-second steps")
        XCTAssertTrue(FileOperationService.isNewer(base.addingTimeInterval(3), than: base))
        XCTAssertFalse(FileOperationService.isNewer(base, than: base.addingTimeInterval(60)))
        XCTAssertFalse(FileOperationService.isNewer(nil, than: base))
    }

    func test_ConflictDialog_SaysWhenTheDestinationFileIsNewer() {
        let note = String(localized: "The file in the destination is newer than the one that would replace it.")
        let newer = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: false, dstHasTrash: true, dstIsNewer: true)
        XCTAssertEqual(newer.introParagraphs.first, note)
        XCTAssertTrue(newer.defaultIsSkip, "keeping the newer file is the default")
        XCTAssertEqual(newer.keyboardLine, String(localized: "Keyboard: ↩ Skip · ⌘O Overwrite · ⌘U Rename · ⎋ Cancel"))
        let older = ConflictPromptPlan.plan(srcIsDir: false, dstIsDir: false, dstHasTrash: true, dstIsNewer: false)
        XCTAssertFalse(older.introParagraphs.contains(note))
        XCTAssertFalse(older.defaultIsSkip)
        let folders = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: true, dstIsNewer: true)
        XCTAssertFalse(folders.introParagraphs.contains(note), "a folder date says nothing about the files inside")
    }

    /// Return skips and the focus sits on Skip when the destination file is
    /// newer; otherwise Return overwrites as before.
    @MainActor
    func test_ConflictAlert_NewerDestination_SkipIsTheDefault() {
        let url = URL(fileURLWithPath: "/x/newer.txt")
        let source = ConflictItemMetadata(isDirectory: false, isSymbolicLink: false, size: 1,
                                          modificationDate: Date(timeIntervalSince1970: 1_000), hasTrash: true)
        let newerDestination = ConflictItemMetadata(isDirectory: false, isSymbolicLink: false, size: 1,
                                                    modificationDate: Date(timeIntervalSince1970: 5_000), hasTrash: true)
        let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: url, source: source, destination: newerDestination)
        let overwrite = alert.buttons[0], skip = alert.buttons[1]
        XCTAssertEqual(skip.keyEquivalent, "\r")
        XCTAssertEqual(overwrite.keyEquivalent, "o")
        XCTAssertEqual(overwrite.keyEquivalentModifierMask, [.command])
        XCTAssertTrue(AppViewModel.defaultButton(of: alert) === skip, "Return and the keyboard focus go to Skip")

        let (plain, _) = AppViewModel.makeConflictAlert(destinationURL: url, source: newerDestination, destination: source)
        XCTAssertTrue(AppViewModel.defaultButton(of: plain) === plain.buttons[0], "an older destination: Return overwrites")
        XCTAssertEqual(plain.buttons[1].keyEquivalent, "s")
    }
}
