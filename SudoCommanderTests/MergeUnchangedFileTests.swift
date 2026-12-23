import Darwin
import XCTest
@testable import SudoCommander

/// The shared rule of merge and sync quick mode: same size and a modification
/// date at most two seconds apart (ADR 0019).
final class UnchangedFileCheckTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func check(size: Int64 = 4, _ sourceDate: Date?, _ destinationDate: Date?, destinationSize: Int64 = 4) -> Bool {
        UnchangedFileCheck.isUnchanged(sourceSize: size, sourceDate: sourceDate,
                                       destinationSize: destinationSize, destinationDate: destinationDate)
    }

    func test_UnchangedFileCheck_SameSizeSameDate_IsUnchanged() {
        XCTAssertTrue(check(base, base))
        XCTAssertTrue(check(size: 0, base, base, destinationSize: 0), "empty files too")
    }

    func test_UnchangedFileCheck_WithinTwoSeconds_IsUnchanged() {
        for offset in [0.5, -0.5, 2, -2] {
            XCTAssertTrue(check(base, base.addingTimeInterval(offset)), "offset \(offset)")
        }
    }

    func test_UnchangedFileCheck_BeyondTwoSeconds_IsChanged() {
        for offset in [2.001, -2.001, 3600, -3600] {
            XCTAssertFalse(check(base, base.addingTimeInterval(offset)), "offset \(offset)")
        }
    }

    func test_UnchangedFileCheck_DifferentSize_IsChanged() {
        XCTAssertFalse(check(size: 5, base, base, destinationSize: 4))
    }

    func test_UnchangedFileCheck_MissingDate_IsChanged() {
        XCTAssertFalse(check(nil, base))
        XCTAssertFalse(check(base, nil))
        XCTAssertFalse(check(nil, nil))
    }

    /// For a later date exactly one holds: unchanged within the two-second tolerance,
    /// newer beyond it.
    func test_UnchangedFileCheck_ToleranceMatchesNewerThreshold() {
        for offset in [1.0, 2, 2.001, 3] {
            let later = base.addingTimeInterval(offset)
            XCTAssertNotEqual(check(base, later), FileOperationService.isNewer(later, than: base), "offset \(offset)")
        }
    }
}

/// A folder merge (F5 onto an existing folder) skips a destination file with the
/// same size and a modification date within ±2 s (ADR 0019). Without the skip,
/// every run was a full copy, and every old version went to the Trash of the
/// destination volume.
final class MergeUnchangedFileTests: XCTestCase {

    private var sourceDir: URL!
    private var destDir: URL!
    private let service = FileOperationService()
    /// A whole second in the past: no sub-second parts, no clash with "now".
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MergeUnchanged-\(UUID().uuidString)")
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

    private var sourceProject: URL { sourceDir.appendingPathComponent("Project") }
    private var destinationProject: URL { destDir.appendingPathComponent("Project") }

    private func write(_ text: String, to url: URL, modified: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func inode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    /// Temp and backup siblings the merge would leave behind on a failure.
    private func siblings(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".sudocommander-inprogress-") }
    }

    /// Merges "Project" (folder question → overwrite) and answers every file question with `answer`.
    private func resolver(_ questions: Questions = Questions(),
                          answer: FileOperationConflictDecision? = nil) -> FileOperationService.ConflictResolver {
        { source, _ in
            questions.names.append(source.lastPathComponent)
            if source.lastPathComponent == "Project" {
                return FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
            }
            return answer
        }
    }

    /// Same content length on both sides but different bytes: a skip keeps
    /// "BBBB", a replacement shows "AAAA".
    private func makePair(_ name: String, sourceDate: Date, destinationDate: Date) throws {
        try write("AAAA", to: sourceProject.appendingPathComponent(name), modified: sourceDate)
        try write("BBBB", to: destinationProject.appendingPathComponent(name), modified: destinationDate)
    }

    func test_MergeCopy_UnchangedFile_IsSkippedAndKeepsDestinationIdentity() async throws {
        try makePair("a.txt", sourceDate: baseDate, destinationDate: baseDate)
        let destination = destinationProject.appendingPathComponent("a.txt")
        let inodeBefore = try inode(destination)

        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())

        XCTAssertEqual(try read(destination), "BBBB", "same size and date: the destination file is not touched")
        XCTAssertEqual(try inode(destination), inodeBefore, "no replacement, so no new inode")
        XCTAssertEqual(try siblings(in: destinationProject), [])
    }

    func test_MergeCopy_SameSizeDifferentDate_IsReplaced() async throws {
        // Three seconds: just outside the two-second tolerance.
        try makePair("a.txt", sourceDate: baseDate.addingTimeInterval(3), destinationDate: baseDate)
        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("a.txt")), "AAAA")
    }

    func test_MergeCopy_DifferentSize_IsReplaced() async throws {
        try write("AAAAA", to: sourceProject.appendingPathComponent("a.txt"), modified: baseDate)
        try write("BBBB", to: destinationProject.appendingPathComponent("a.txt"), modified: baseDate)
        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("a.txt")), "AAAAA")
    }

    func test_MergeCopy_SourceNewerBeyondTolerance_IsReplacedWithoutQuestion() async throws {
        try makePair("a.txt", sourceDate: baseDate.addingTimeInterval(3600), destinationDate: baseDate)
        let questions = Questions()
        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver(questions))
        XCTAssertEqual(questions.names, ["Project"], "only the folder question; an older destination file is replaced")
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("a.txt")), "AAAA")
    }

    func test_MergeCopy_NewerDestination_StillAsks() async throws {
        try makePair("a.txt", sourceDate: baseDate, destinationDate: baseDate.addingTimeInterval(3600))
        let questions = Questions()
        let skip = FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver(questions, answer: skip))
        XCTAssertEqual(questions.names, ["Project", "a.txt"])
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("a.txt")), "BBBB")
    }

    /// Symlinks are classified as files by `entryKind`. Two links with the
    /// same target length and the same link date are no "unchanged file":
    /// the source link replaces the destination link as before.
    func test_MergeCopy_SymlinkPair_IsNotSkippedAsUnchanged() async throws {
        let sourceLink = sourceProject.appendingPathComponent("link")
        let destinationLink = destinationProject.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: sourceProject, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationProject, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sourceLink.path, withDestinationPath: "target-a")
        try FileManager.default.createSymbolicLink(atPath: destinationLink.path, withDestinationPath: "target-b")
        for link in [sourceLink, destinationLink] {
            var times = [timespec](repeating: timespec(tv_sec: Int(baseDate.timeIntervalSince1970), tv_nsec: 0), count: 2)
            XCTAssertEqual(utimensat(AT_FDCWD, link.path, &times, AT_SYMLINK_NOFOLLOW), 0)
        }

        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())

        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destinationLink.path), "target-a")
    }

    /// The pre-walk counts skipped files, so their bytes must count as processed.
    /// Otherwise the progress bar stops short of 100 %. A further top-level item
    /// after the merged folder starts from the merge's total, so the bar never
    /// runs backwards.
    func test_MergeCopy_SkippedFiles_ProgressReachesTotal() async throws {
        try makePair("a.txt", sourceDate: baseDate, destinationDate: baseDate)            // skipped, 4 bytes
        try write("xyz", to: sourceProject.appendingPathComponent("sub/b.txt"), modified: baseDate)
        try write("uvw", to: destinationProject.appendingPathComponent("sub/b.txt"), modified: baseDate)  // skipped, 3
        try makePair("c.txt", sourceDate: baseDate.addingTimeInterval(3600), destinationDate: baseDate) // copied, 4
        let extra = sourceDir.appendingPathComponent("extra.txt")
        try write("12345", to: extra, modified: baseDate)                                  // new top-level item, 5
        let log = ProgressLog()

        _ = try await service.copy(urls: [sourceProject, extra], to: destDir,
                                   progress: { log.events.append($0) }, conflictResolver: resolver())

        let done = log.events.map(\.bytesDone)
        XCTAssertEqual(done, done.sorted(), "progress never runs backwards: \(done)")
        let last = try XCTUnwrap(log.events.last)
        XCTAssertEqual(last.bytesTotal, 16)
        XCTAssertEqual(last.bytesDone, 16, "skipped and copied bytes add up to the total: \(done)")
    }

    /// On a case-insensitive volume "README.md" finds "readme.md". Skipping it
    /// would keep the old spelling for good. So the file is replaced, and the
    /// destination takes the source spelling.
    func test_MergeCopy_UnchangedFile_CaseOnlySpelling_IsReplaced() async throws {
        let caseSensitive = try destDir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames ?? false
        try XCTSkipIf(caseSensitive, "needs a case-insensitive volume")
        try write("AAAA", to: sourceProject.appendingPathComponent("README.md"), modified: baseDate)
        try write("BBBB", to: destinationProject.appendingPathComponent("readme.md"), modified: baseDate)

        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())

        let names = try FileManager.default.contentsOfDirectory(atPath: destinationProject.path)
        XCTAssertEqual(names, ["README.md"])
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("README.md")), "AAAA")
        XCTAssertEqual(service.unchangedFilesSkipped, 0, "nothing was skipped")
    }

    /// Lists a fixed set of URLs for chosen folders — stands in for a
    /// case-sensitive source volume that holds "README.md" and "readme.md".
    private final class ListingFileManager: FileManager {
        private let listings: [String: [URL]]
        init(listings: [String: [URL]]) {
            self.listings = listings
            super.init()
        }
        override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                          options mask: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
            if let listing = listings[url.standardizedFileURL.path] { return listing }
            return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        }
    }

    func test_Merge_CaseTwins_PreservesBothContentsAndReportsUnrepresentableGroup() async throws {
        let source = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let target = try TestDiskVolume.mount(format: "APFS", for: self)
        for moving in [true, false] {
            for reversed in [true, false] {
                for existing in [true, false] {
                    try await assertTwinMerge(source: source, target: target, moving: moving,
                                              reversed: reversed, existing: existing, bothFit: false)
                }
            }
            try await assertTwinMerge(source: source, target: source, moving: moving,
                                      reversed: false, existing: true, bothFit: true)
            for replacingFile in [true, false] {
                try await assertNewSubtreeCollision(source: source, target: target, moving: moving,
                                                    replacingFile: replacingFile)
            }
        }
    }

    private func assertNewSubtreeCollision(source: URL, target: URL, moving: Bool, replacingFile: Bool) async throws {
        let project = source.appendingPathComponent("\(UUID())/Project")
        let output = target.appendingPathComponent(UUID().uuidString)
        let merged = output.appendingPathComponent("Project")
        let dstSub = merged.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: merged, withIntermediateDirectories: true)
        try write("upper", to: project.appendingPathComponent("sub/inner/Foo"), modified: baseDate)
        try write("lower", to: project.appendingPathComponent("sub/inner/foo"), modified: baseDate)
        if replacingFile { try write("original", to: dstSub, modified: baseDate) }
        do {
            if moving { _ = try await service.move(urls: [project], to: output, conflictResolver: resolver()) }
            else { _ = try await service.copy(urls: [project], to: output, conflictResolver: resolver()) }
            XCTFail("a staged folder cannot publish a collapsed pair")
        } catch let error as FileOperationBatchError {
            XCTAssertTrue(error.failures.contains { $0.contains("Foo") && $0.contains("foo") }, "\(error.failures)")
        }
        XCTAssertEqual(try read(project.appendingPathComponent("sub/inner/Foo")), "upper")
        XCTAssertEqual(try read(project.appendingPathComponent("sub/inner/foo")), "lower")
        if replacingFile { XCTAssertEqual(try read(dstSub), "original") }
        else { XCTAssertFalse(FileManager.default.fileExists(atPath: dstSub.path)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: merged.path), replacingFile ? ["sub"] : [],
                       "neither a partial destination nor a hidden staging or backup sibling should remain")
    }

    func test_CollisionGroups_UnknownTarget_ProtectsUnicodeCaseVariantsBeforeEitherIsWritten() {
        XCTAssertEqual(VolumeNameRules.collisions(["ς", "x", "Σ"], caseSensitive: nil), [["Σ", "ς"]])
        XCTAssertTrue(VolumeNameRules.collisions(["Foo", "foo"], caseSensitive: true).isEmpty)
        XCTAssertTrue(VolumeNameRules.collisions(["only"], caseSensitive: nil).isEmpty)
    }

    func test_TopLevelMultiselection_CaseTwinsDoNotOverwriteEachOtherWithApplyToAll() async throws {
        let sensitive = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let insensitive = try TestDiskVolume.mount(format: "APFS", for: self)
        for move in [true, false] {
            for useItems in [true, false] {
                let folder = sensitive.appendingPathComponent(UUID().uuidString)
                let output = insensitive.appendingPathComponent(UUID().uuidString)
                let names = ["Foo", "foo", "other"]
                let urls = names.map { folder.appendingPathComponent($0) }
                for (index, url) in urls.enumerated() { try write("value-\(index)", to: url, modified: baseDate) }
                let old = output.appendingPathComponent("Foo")
                try write("prior", to: old, modified: baseDate)
                let items = zip(urls, names).map { url, name in
                    FileItem(id: url.path, url: url, name: name, displayName: name, kind: .regularFile, size: 7,
                             modificationDate: baseDate, typeDescription: "", isHidden: false, isDirectoryLike: false)
                }
                let questions = Questions()
                let answer = resolver(questions, answer: .init(resolution: .overwrite, applyToAll: true))
                do {
                    switch (move, useItems) {
                    case (true, true): _ = try await service.move(items: items, to: output, conflictResolver: answer)
                    case (true, false): _ = try await service.move(urls: urls, to: output, conflictResolver: answer)
                    case (false, true): _ = try await service.copy(items: items, to: output, conflictResolver: answer)
                    case (false, false): _ = try await service.copy(urls: urls, to: output, conflictResolver: answer)
                    }
                    XCTFail("an unrepresentable group is not a successful multi-selection")
                } catch let error as FileOperationBatchError {
                    XCTAssertEqual(error.succeededCount, 1)
                    XCTAssertTrue(error.failures.contains { $0.contains("Foo") && $0.contains("foo") })
                }
                XCTAssertTrue(questions.names.isEmpty)
                XCTAssertEqual(try read(old), "prior")
                for i in 0..<2 { XCTAssertEqual(try read(urls[i]), "value-\(i)") }
                XCTAssertEqual(try read(output.appendingPathComponent("other")), "value-2")
            }
        }
    }

    func test_MultiSelection_SameBasenameFromDifferentFoldersNeverConsumesEitherSourceOnOverwrite() async throws {
        // Even a case-sensitive target cannot represent *identically* named entries twice.
        // All overwritten versions in the intentionally failing baseline stay on this disposable volume.
        let volume = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        for move in [true, false] {
            let root = volume.appendingPathComponent(UUID().uuidString)
            let files = ["first/shared", "second/shared", "first/unrelated"].map { root.appendingPathComponent($0) }
            for (index, file) in files.enumerated() { try write("source-\(index)", to: file, modified: baseDate) }
            let target = root.appendingPathComponent("out")
            let old = target.appendingPathComponent("shared")
            try write("old destination", to: old, modified: baseDate)
            let questions = Questions()
            let answer = resolver(questions, answer: .init(resolution: .overwrite, applyToAll: true))
            do {
                if move { _ = try await service.move(urls: files, to: target, conflictResolver: answer) }
                else { _ = try await service.copy(urls: files, to: target, conflictResolver: answer) }
                XCTFail("unrelated succeeds but both same-name sources need an explicit choice")
            } catch let error as FileOperationBatchError {
                XCTAssertEqual(error.succeededCount, 1)
                XCTAssertTrue(error.failures.contains { $0.contains("first/shared") && $0.contains("second/shared") })
            }
            XCTAssertTrue(questions.names.isEmpty)
            XCTAssertEqual(try read(old), "old destination")
            XCTAssertEqual(try read(files[0]), "source-0")
            XCTAssertEqual(try read(files[1]), "source-1")
            XCTAssertEqual(try read(target.appendingPathComponent("unrelated")), "source-2")
        }
    }

    func test_AutomaticRename_DifferentSourcesWithTheSameNameCanStillBothBeCopied() async throws {
        let files = ["first/data", "second/data"].map { sourceDir.appendingPathComponent($0) }
        for (index, file) in files.enumerated() { try write("source-\(index)", to: file, modified: baseDate) }
        let count = try await service.copy(urls: files, to: destDir)
        XCTAssertEqual(count, 2)
        let copies = try FileManager.default.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(try copies.map { try read($0) }), ["source-0", "source-1"])
    }

    func test_AutomaticRename_TopLevelCaseAndExactTwins_CopyAndMoveWithoutClobbering() async throws {
        let volume = try TestDiskVolume.mount(format: "APFS", for: self)
        for moving in [false, true] {
            let root = volume.appendingPathComponent(UUID().uuidString)
            let sources = ["first/Report", "second/report", "third/Report"].map { root.appendingPathComponent($0) }
            let target = root.appendingPathComponent("out")
            for (index, source) in sources.enumerated() { try write("value-\(index)", to: source, modified: baseDate) }
            try write("old", to: target.appendingPathComponent("Report"), modified: baseDate)
            let count: Int
            if moving {
                count = try await service.move(urls: sources, to: target)
            } else {
                count = try await service.copy(urls: sources, to: target)
            }
            XCTAssertEqual(count, 3)
            let destinations = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            XCTAssertEqual(Set(try destinations.map { try read($0) }), ["old", "value-0", "value-1", "value-2"])
            XCTAssertEqual(try read(target.appendingPathComponent("Report")), "old")
            for source in sources { XCTAssertEqual(FileManager.default.fileExists(atPath: source.path), !moving) }
        }
    }

    private func assertTwinMerge(source: URL, target: URL, moving: Bool, reversed: Bool,
                                 existing: Bool, bothFit: Bool) async throws {
        let project = source.appendingPathComponent("\(UUID())/Project")
        let folder = project.appendingPathComponent("sub")
        let output = target.appendingPathComponent(UUID().uuidString)
        let merged = output.appendingPathComponent("Project/sub")
        try FileManager.default.createDirectory(at: merged, withIntermediateDirectories: true)
        let names = ["README.md", "readme.md", "other.txt"]
        let contents = ["UPPERCASE", "lower", "unrelated"]
        let files = names.map { folder.appendingPathComponent($0) }
        for (file, value) in zip(files, contents) { try write(value, to: file, modified: baseDate) }
        let old = merged.appendingPathComponent("README.md")
        if existing { try write("existing destination", to: old, modified: baseDate) }
        let fm = ListingFileManager(listings: [folder.standardizedFileURL.path: reversed ? Array(files.reversed()) : files])
        let ops = FileOperationService(fileManager: fm)
        do {
            if moving { _ = try await ops.move(urls: [project], to: output, conflictResolver: resolver()) }
            else { _ = try await ops.copy(urls: [project], to: output, conflictResolver: resolver()) }
            XCTAssertTrue(bothFit, "a collision cannot be reported as success")
        } catch let error as FileOperationBatchError {
            XCTAssertFalse(bothFit, "\(error.failures)")
            for name in names.prefix(2) { XCTAssertTrue(error.failures.contains { $0.contains(name) }, "\(error.failures)") }
        }
        for (index, file) in files.enumerated() {
            if bothFit || index == 2 {
                XCTAssertEqual(try read(merged.appendingPathComponent(names[index])), contents[index])
            }
            if !moving || (!bothFit && index < 2) { XCTAssertEqual(try read(file), contents[index]) }
            else { XCTAssertFalse(fm.fileExists(atPath: file.path)) }
        }
        if !bothFit {
            if existing { XCTAssertEqual(try read(old), "existing destination") }
            else { XCTAssertFalse(fm.fileExists(atPath: old.path)) }
        }
    }

    /// The merge dialog is shared by copy, move and remote upload; only the
    /// local copy skips unchanged files, so only its text says so.
    func test_ConflictPromptPlan_MergeText_PromisesTheSkipOnlyForCopies() {
        let skipText = String(localized: """
            Folders are merged: files with the same name are replaced unless unchanged (same size and \
            modification date) — you are asked first where the destination file is newer; everything else \
            (including anything present only in the destination) is preserved.
            """)
        let replaceText = String(localized: """
            Folders are merged: files with the same name are replaced — you are asked first where the \
            destination file is newer; everything else (including anything present only in the destination) \
            is preserved.
            """)
        let copy = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: true, mergeSkipsUnchanged: true)
        let move = ConflictPromptPlan.plan(srcIsDir: true, dstIsDir: true, dstHasTrash: true, mergeSkipsUnchanged: false)
        XCTAssertEqual(copy.introParagraphs.first, skipText)
        XCTAssertEqual(move.introParagraphs.first, replaceText)
        XCTAssertNotEqual(skipText, replaceText)
    }

    @MainActor
    func test_MergeCopy_SkippedFiles_AreReportedInSummary() async throws {
        try makePair("a.txt", sourceDate: baseDate, destinationDate: baseDate)
        try makePair("sub/b.txt", sourceDate: baseDate, destinationDate: baseDate)
        try write("new", to: sourceProject.appendingPathComponent("new.txt"), modified: baseDate)

        _ = try await service.copy(urls: [sourceProject], to: destDir, conflictResolver: resolver())

        let note = String(localized: "\(2) unchanged files skipped")
        XCTAssertEqual(AppViewModel.skippedEntriesSuffix(service), " · " + note)

        // The next operation starts with a fresh count.
        let other = sourceDir.appendingPathComponent("other.txt")
        try write("x", to: other, modified: baseDate)
        _ = try await service.copy(urls: [other], to: destDir)
        XCTAssertEqual(AppViewModel.skippedEntriesSuffix(service), "")
    }

    /// A move must drain the source: an unchanged file is moved, not skipped.
    func test_MergeMove_UnchangedFile_StillMoves() async throws {
        try makePair("a.txt", sourceDate: baseDate, destinationDate: baseDate)
        _ = try await service.move(urls: [sourceProject], to: destDir, conflictResolver: resolver())
        XCTAssertEqual(try read(destinationProject.appendingPathComponent("a.txt")), "AAAA")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceProject.path), "the drained source folder is removed")
    }
}
