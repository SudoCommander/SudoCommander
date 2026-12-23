import Darwin
import XCTest
@testable import SudoCommander

/// Recursive directory sync: planner, executor, `SyncGuard` and the direction
/// switches of `SyncSession`. Every test uses a fresh temp folder. The executor
/// gets an injected `trash` handler (`removeItem`), so the tests do not fill the
/// real Trash.
final class DirectorySynchronizerTests: XCTestCase {
    private var root: URL!
    private var src: URL!
    private var dst: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncTests-\(UUID().uuidString)")
        src = root.appendingPathComponent("src")
        dst = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ rel: String, _ content: String, in base: URL) throws {
        let url = base.appendingPathComponent(rel)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.data(using: .utf8)!.write(to: url)
    }

    private func makePlan(
        mode: SyncCompareMode = .quick,
        scope: SyncScope = .oneWay(.leftToRight)
    ) async throws -> SyncPlan {
        try await DirectorySynchronizer.makePlan(left: src, right: dst, scope: scope, mode: mode)
    }

    private func entry(_ plan: SyncPlan, _ rel: String) -> SyncEntry? {
        plan.entries.first { $0.relativePath == rel }
    }

    // MARK: Planner

    func test_Plan_NewFile_IsCopyNew() async throws {
        try write("a.txt", "hello", in: src)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "a.txt")?.action, .copyNew)
        XCTAssertEqual(entry(plan, "a.txt")?.byteCount, 5)
    }

    func test_Plan_IdenticalFile_NoEntry() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)   // same size and, below, the same date → quick-identical
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try setDate("same.txt", in: src, date)
        try setDate("same.txt", in: dst, date)
        let plan = try await makePlan()
        XCTAssertNil(entry(plan, "same.txt"))
        XCTAssertEqual(plan.identicalCount, 1)
    }

    func test_Plan_DeepMode_DetectsSameSizeDifferentContent() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)
        let plan = try await makePlan(mode: .deep)
        XCTAssertEqual(entry(plan, "same.txt")?.action, .replace)
        XCTAssertEqual(plan.identicalCount, 0)
    }

    /// The preview lists folders first and names in Finder order.
    func test_Plan_ListsFoldersFirstAndNamesCaseInsensitively() async throws {
        try write("zeta.txt", "z", in: src)
        try write("Alpha.txt", "a", in: src)
        try write("beta.txt", "b", in: src)
        try write("Folder/inner.txt", "i", in: src)
        let plan = try await makePlan()
        let order = plan.entries.map(\.relativePath)
        // A folder missing on the other side is one entry (copied whole).
        XCTAssertEqual(order, ["Folder", "Alpha.txt", "beta.txt", "zeta.txt"], "\(order)")
    }

    func test_Plan_DifferentSize_IsReplace() async throws {
        try write("f.txt", "12345", in: src)
        try write("f.txt", "12", in: dst)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "f.txt")?.action, .replace)
    }

    /// Two-way mode has no single destination. Its note names the newer side
    /// ("left is newer", "right is newer") instead of "destination is newer".
    func test_NewerSideNote_NamesTheSideInBothWaysMode() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: old, destination: new, bothWays: false, direction: .leftToRight),
                       String(localized: " · destination is newer"))
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: new, destination: old, bothWays: false, direction: .leftToRight), "")
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: old, destination: new, bothWays: true, direction: .leftToRight),
                       String(localized: " · right is newer"))
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: new, destination: old, bothWays: true, direction: .leftToRight),
                       String(localized: " · left is newer"))
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: new, destination: old, bothWays: true, direction: .rightToLeft),
                       String(localized: " · right is newer"))
        XCTAssertEqual(DirectorySynchronizer.newerSideNote(source: old, destination: old, bothWays: true, direction: .leftToRight), "")
    }

    func test_Plan_DifferentSize_NotesWhenTheDestinationIsNewer() async throws {
        try write("f.txt", "12345", in: src)
        try write("f.txt", "12", in: dst)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                              ofItemAtPath: dst.appendingPathComponent("f.txt").path)
        let plan = try await makePlan()
        let replaced = try XCTUnwrap(entry(plan, "f.txt"))
        XCTAssertEqual(replaced.action, .replace)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertTrue(replaced.detail.contains(german ? "Ziel ist neuer" : "destination is newer"), replaced.detail)
        XCTAssertFalse(replaced.isSelected, "overwriting a newer file starts unticked, as the merge asks first (ADR 0020)")
    }

    func test_Plan_ExtraInDestination_IsDeleteExtra_Deselected() async throws {
        try write("only-dst.txt", "x", in: dst)
        let plan = try await makePlan()
        let extra = entry(plan, "only-dst.txt")
        XCTAssertEqual(extra?.action, .deleteExtra)
        XCTAssertEqual(extra?.isSelected, false, "Delete entries start deselected")
    }

    func test_Plan_NestedDifference_UsesRelativePath() async throws {
        try write("a/b/deep.txt", "data", in: src)
        try write("a/b/deep.txt", "data-long", in: dst)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "a/b/deep.txt")?.action, .replace)
    }

    func test_Plan_NewDirectory_AggregatesBytes() async throws {
        try write("new/x.bin", "12345678", in: src)   // 8 bytes
        try write("new/sub/y.bin", "1234", in: src)   // 4 bytes
        let plan = try await makePlan()
        let dir = entry(plan, "new")
        XCTAssertEqual(dir?.action, .copyNew)
        XCTAssertEqual(dir?.isDirectory, true)
        XCTAssertEqual(dir?.byteCount, 12)
        // Children do NOT appear individually — the folder is the unit.
        XCTAssertNil(entry(plan, "new/x.bin"))
    }

    func test_Plan_KindConflict_FileVsDirectory_IsReplace() async throws {
        try write("thing", "file-content", in: src)
        try FileManager.default.createDirectory(
            at: dst.appendingPathComponent("thing"),
            withIntermediateDirectories: true
        )
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "thing")?.action, .replace)
        XCTAssertEqual(entry(plan, "thing")?.detail, String(localized: "Type differs"))
        XCTAssertEqual(entry(plan, "thing")?.isSelected, false,
                       "Replacing a destination folder must be an explicit opt-in (folder protection)")
    }

    func test_Plan_KindConflict_DirectoryVsFile_StaysPreselected() async throws {
        try FileManager.default.createDirectory(
            at: src.appendingPathComponent("thing"), withIntermediateDirectories: true)
        try write("thing", "file-content", in: dst)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "thing")?.action, .replace)
        XCTAssertEqual(entry(plan, "thing")?.isSelected, true)
    }

    func test_Plan_SymlinkTargets_ComparedNotFollowed() async throws {
        try write("real.txt", "x", in: src)
        try write("real.txt", "x", in: dst)
        try FileManager.default.createSymbolicLink(
            at: src.appendingPathComponent("link"), withDestinationURL: src.appendingPathComponent("real.txt"))
        try FileManager.default.createSymbolicLink(
            at: dst.appendingPathComponent("link"), withDestinationURL: dst.appendingPathComponent("other.txt"))
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "link")?.action, .replace)
        XCTAssertEqual(entry(plan, "link")?.detail, String(localized: "Symlink target differs"))
    }

    func test_Plan_HiddenFiles_AreIncluded() async throws {
        try write(".hidden", "secret", in: src)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, ".hidden")?.action, .copyNew)
    }

    // MARK: Special files; roots that change after planning

    func test_Plan_SpecialFilePair_IsWarnedAndNeverReportedIdentical() async throws {
        XCTAssertEqual(mkfifo(src.appendingPathComponent("events").path, 0o600), 0)
        XCTAssertEqual(mkfifo(dst.appendingPathComponent("events").path, 0o600), 0)
        try write("normal.txt", "copy me", in: src)

        let plan = try await makePlan()

        XCTAssertEqual(plan.identicalCount, 0)
        XCTAssertEqual(plan.readWarnings.count, 1)
        XCTAssertNil(entry(plan, "events"))
        XCTAssertEqual(entry(plan, "normal.txt")?.action, .copyNew)
    }

    func test_Plan_SpecialDestination_IsNeverOverwrittenOrDeleted() async throws {
        try write("events", "regular file", in: src)
        XCTAssertEqual(mkfifo(dst.appendingPathComponent("events").path, 0o600), 0)
        XCTAssertEqual(mkfifo(dst.appendingPathComponent("extra").path, 0o600), 0)

        let plan = try await makePlan()

        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.readWarnings.count, 2)
    }

    func test_Plan_NewTreeContainingSpecialFile_IsWarnedBeforeExecution() async throws {
        try write("new-tree/file.txt", "data", in: src)
        XCTAssertEqual(mkfifo(src.appendingPathComponent("new-tree/events").path, 0o600), 0)

        let plan = try await makePlan()

        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.readWarnings.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("new-tree").path))
    }

    func test_Execute_ParentReplacedWithSymlink_DoesNotDeleteOutsideTarget() async throws {
        try FileManager.default.createDirectory(at: src.appendingPathComponent("nested"), withIntermediateDirectories: false)
        try write("nested/keep.txt", "target", in: dst)
        let plan = try await makePlan()
        let outside = root.appendingPathComponent("outside")
        try write("keep.txt", "outside", in: outside)
        try FileManager.default.removeItem(at: dst.appendingPathComponent("nested"))
        try FileManager.default.createSymbolicLink(at: dst.appendingPathComponent("nested"), withDestinationURL: outside)

        let result = try await executeSelected(plan, includeDeletions: true)

        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("keep.txt"), encoding: .utf8), "outside")
    }

    private func executeSelected(_ plan: SyncPlan, includeDeletions: Bool = false) async throws -> SyncRunResult {
        var entries = plan.entries
        if includeDeletions {
            for index in entries.indices where entries[index].action == .deleteExtra {
                entries[index].isSelected = true
            }
        }
        let selected = entries.filter(\.isSelected)
        return try await DirectorySynchronizer.execute(
            entries: selected,
            left: src,
            right: dst,
            trash: { try FileManager.default.removeItem(at: $0) }
        )
    }

    func test_Execute_TargetRootReplacedBySymlink_DoesNotDeleteOutsideTarget() async throws {
        try write("keep.txt", "target", in: dst)
        let plan = try await makePlan()
        let outside = root.appendingPathComponent("outside")
        try write("keep.txt", "outside", in: outside)
        try FileManager.default.moveItem(at: dst, to: root.appendingPathComponent("old-target"))
        try FileManager.default.createSymbolicLink(at: dst, withDestinationURL: outside)

        let result = try await executeSelected(plan, includeDeletions: true)

        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("keep.txt"), encoding: .utf8), "outside")
    }

    func test_Execute_SourceRootReplacedAtSamePath_DoesNotCopyUnreviewedData() async throws {
        try write("new.txt", "reviewed", in: src)
        let plan = try await makePlan()
        try FileManager.default.moveItem(at: src, to: root.appendingPathComponent("old-source"))
        try write("new.txt", "unreviewed", in: src)

        let result = try await executeSelected(plan)

        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("new.txt").path))
    }

    func test_Execute_UnchangedRootSymlink_IsSupported() async throws {
        let realSource = root.appendingPathComponent("real-source")
        try FileManager.default.moveItem(at: src, to: realSource)
        try FileManager.default.createSymbolicLink(at: src, withDestinationURL: realSource)
        try write("new.txt", "reviewed", in: src)

        let result = try await executeSelected(try await makePlan())

        XCTAssertEqual(result.doneCount, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("new.txt"), encoding: .utf8), "reviewed")
    }

    func test_Plan_ExtraTargetTreeContainingSpecialFile_IsExcluded() async throws {
        try write("extra-tree/keep.txt", "data", in: dst)
        XCTAssertEqual(mkfifo(dst.appendingPathComponent("extra-tree/events").path, 0o600), 0)

        let plan = try await makePlan()

        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.readWarnings.count, 1)
    }

    func test_Plan_TypeConflictWithSpecialTargetDescendant_IsExcluded() async throws {
        try write("thing", "source file", in: src)
        try write("thing/keep.txt", "target data", in: dst)
        XCTAssertEqual(mkfifo(dst.appendingPathComponent("thing/events").path, 0o600), 0)

        let plan = try await makePlan()

        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.readWarnings.count, 1)
    }

    // MARK: Executor

    func test_Execute_CopiesNewNestedTree() async throws {
        try write("a/b/c.txt", "content", in: src)
        let result = try await executeSelected(try await makePlan())
        XCTAssertEqual(result.failures.count, 0)
        let copied = dst.appendingPathComponent("a/b/c.txt")
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), "content")
    }

    func test_Execute_ReplaceKeepsTargetOnContent() async throws {
        try write("f.txt", "NEW-from-src", in: src)
        try write("f.txt", "old", in: dst)
        let result = try await executeSelected(try await makePlan())
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(
            try String(contentsOf: dst.appendingPathComponent("f.txt"), encoding: .utf8),
            "NEW-from-src"
        )
        // No temp sibling left behind
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dst.path)
            .filter { $0.hasPrefix(".sync-tmp-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func test_Execute_DeleteExtra_UsesInjectedTrash() async throws {
        try write("gone.txt", "x", in: dst)
        let result = try await executeSelected(try await makePlan(), includeDeletions: true)
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("gone.txt").path))
    }

    func test_Execute_KindConflict_ReplacesDirectoryWithFile() async throws {
        try write("thing", "now-a-file", in: src)
        let dirURL = dst.appendingPathComponent("thing")
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try write("thing/rest.txt", "old", in: dst)
        var plan = try await makePlan()
        _ = try await executeSelected(plan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirURL.appendingPathComponent("rest.txt").path),
                      "without an explicit selection the folder stays")
        for index in plan.entries.indices { plan.entries[index].isSelected = true }
        let result = try await executeSelected(plan)
        XCTAssertEqual(result.failures.count, 0)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir))
        XCTAssertFalse(isDir.boolValue, "the folder was replaced by a file")
    }

    func test_Execute_FailureIsCollected_OthersContinue() async throws {
        try write("ok.txt", "good", in: src)
        try write("broken.txt", "x", in: dst)   // deleteExtra, trash throws
        var plan = try await makePlan()
        for index in plan.entries.indices {
            plan.entries[index].isSelected = true
        }
        let result = try await DirectorySynchronizer.execute(
            entries: plan.entries.filter(\.isSelected),
            left: src,
            right: dst,
            trash: { _ in throw CocoaError(.fileWriteNoPermission) }
        )
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(result.failures.first?.path, "broken.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("ok.txt").path),
                      "the copy entry still ran despite the trash failure")
    }

    // MARK: Replace safety, case folding, unreadable subtrees

    /// The replace path never leaves the target without a valid version. Thanks to
    /// the backup swap, the new version is in place even if the Trash fails. The
    /// old version stays as a backup sibling.
    func test_Execute_Replace_TrashFails_NewVersionStillAtTarget() async throws {
        try write("f.txt", "NEW-long-enough", in: src)
        try write("f.txt", "old", in: dst)
        let plan = try await makePlan()
        let result = try await DirectorySynchronizer.execute(
            entries: plan.entries.filter(\.isSelected),
            left: src,
            right: dst,
            trash: { _ in throw CocoaError(.fileWriteNoPermission) }
        )
        XCTAssertEqual(
            try String(contentsOf: dst.appendingPathComponent("f.txt"), encoding: .utf8),
            "NEW-long-enough",
            "The new version must be at the destination despite the trash failure"
        )
        XCTAssertEqual(result.failures.count, 1, "backup-sibling notice expected")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dst.path)
            .filter { $0.hasPrefix(".sync-backup-") }
        XCTAssertEqual(leftovers.count, 1, "old version is left alongside as a backup sibling")
        let staging = try FileManager.default.contentsOfDirectory(atPath: dst.path)
            .filter { $0.hasPrefix(".sudocommander-trash-") }
        XCTAssertEqual(staging, [], "the backup is back at its sibling name, no staging folder left")
    }

    func test_Execute_Replace_Success_NoSiblingLeftovers() async throws {
        try write("f.txt", "new-content", in: src)
        try write("f.txt", "x", in: dst)
        _ = try await executeSelected(try await makePlan())
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dst.path)
            .filter { $0.hasPrefix(".sync-tmp-") || $0.hasPrefix(".sync-backup-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    /// A case-only difference is one replace entry, never a copyNew + deleteExtra
    /// pair. On case-insensitive APFS both names mean the same file, which the
    /// deletion would move to the Trash.
    func test_Plan_CaseOnlyName_IsSingleReplace_NeverDeletePair() async throws {
        try write("Foo.txt", "source-content", in: src)
        try write("foo.txt", "x", in: dst)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "Foo.txt")?.action, .replace)
        // Language-independent: localized prefix before the interpolated name.
        let spellingPrefix = String(localized: "Spelling differs (“\("\u{1}")”)")
            .components(separatedBy: "\u{1}").first ?? ""
        XCTAssertTrue(entry(plan, "Foo.txt")?.detail.hasPrefix(spellingPrefix) ?? false)
        XCTAssertFalse(plan.entries.contains { $0.action == .deleteExtra },
                       "No deleteExtra for the case-variant twin")
    }

    /// A folder with a case-only difference is synced recursively
    /// without planning the folder itself as an action.
    func test_Plan_CaseOnlyDirectory_RecursesWithoutFolderAction() async throws {
        try write("Docs/same.txt", "abc", in: src)
        try write("docs/same.txt", "xyz", in: dst)   // same size and, below, the same date
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try setDate("Docs/same.txt", in: src, date)
        try setDate("docs/same.txt", in: dst, date)
        let plan = try await makePlan()
        XCTAssertNil(entry(plan, "Docs"))
        XCTAssertNil(entry(plan, "docs"))
        XCTAssertEqual(plan.identicalCount, 1)
        XCTAssertTrue(plan.entries.isEmpty)
    }

    /// Executor: a case-only replace adopts the
    /// source spelling without leaving a duplicate.
    func test_Execute_CaseOnlyReplace_AdoptsSourceSpelling() async throws {
        try write("Foo.txt", "source", in: src)
        try write("foo.txt", "dest", in: dst)
        let result = try await executeSelected(try await makePlan())
        XCTAssertEqual(result.failures.count, 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: dst.path)
            .filter { !$0.hasPrefix(".") }
        XCTAssertEqual(names, ["Foo.txt"], "exactly one file, in the source spelling")
        XCTAssertEqual(
            try String(contentsOf: dst.appendingPathComponent("Foo.txt"), encoding: .utf8),
            "source"
        )
    }

    /// An unreadable SOURCE subtree must not produce
    /// deleteExtra entries for its destination counterparts — the
    /// subtree is fully excluded and listed as a warning.
    func test_Plan_UnreadableSourceSubtree_NoDeleteExtra_WarningListed() async throws {
        try write("sub/secret.txt", "source", in: src)
        try write("sub/secret.txt", "dest-version-long", in: dst)
        let subURL = src.appendingPathComponent("sub")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: subURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subURL.path)
        }
        let plan = try await makePlan()
        XCTAssertFalse(plan.entries.contains { $0.action == .deleteExtra },
                       "An unreadable source must not make destination files deletable")
        XCTAssertNil(entry(plan, "sub/secret.txt"),
                     "no action comes out of the unreadable subtree")
        XCTAssertEqual(plan.readWarnings.count, 1)
        XCTAssertTrue(plan.readWarnings[0].hasPrefix("sub/"))
    }

    // MARK: SyncGuard

    func test_Guard_SamePath_CaseVariant_Rejected() throws {
        // The upper-case spelling of the temp folder. On case-insensitive APFS it
        // is the same folder and must be rejected.
        let upper = URL(fileURLWithPath: src.path.uppercased())
        if FileManager.default.fileExists(atPath: upper.path) {
            XCTAssertNotNil(SyncGuard.validate(source: src, destination: upper))
        }
        XCTAssertNotNil(SyncGuard.validate(source: src, destination: src))
    }

    func test_Guard_Nested_CaseVariant_Rejected() throws {
        let child = src.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        XCTAssertNotNil(SyncGuard.validate(source: src, destination: child))
        XCTAssertNotNil(SyncGuard.validate(source: child, destination: src))
        // Case variant of the child path
        let childUpper = URL(fileURLWithPath: child.path.uppercased())
        XCTAssertNotNil(SyncGuard.validate(source: URL(fileURLWithPath: src.path.uppercased()),
                                           destination: childUpper))
    }

    func test_Guard_SymlinkAlias_Rejected() throws {
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: src)
        XCTAssertNotNil(SyncGuard.validate(source: src, destination: alias),
                        "A symlink to the same folder must be detected")
    }

    func test_Guard_Siblings_Allowed() throws {
        XCTAssertNil(SyncGuard.validate(source: src, destination: dst))
    }

    // MARK: Subdirectory toggle

    private func makeFlatPlan() async throws -> SyncPlan {
        try await DirectorySynchronizer.makePlan(
            left: src, right: dst, scope: .oneWay(.leftToRight),
            mode: .quick, includeSubdirectories: false
        )
    }

    func test_Plan_NoSubdirs_CommonDirectoriesUntouched() async throws {
        try write("shared/diff.txt", "source-content", in: src)
        try write("shared/diff.txt", "x", in: dst)
        let plan = try await makeFlatPlan()
        XCTAssertTrue(plan.entries.isEmpty,
                      "differences inside shared folders stay out of scope: \(plan.entries.map(\.relativePath))")
        XCTAssertEqual(plan.skippedDirectoryCount, 1)
    }

    func test_Plan_NoSubdirs_TopLevelStillCompared() async throws {
        try write("shared/irrelevant.txt", "x", in: src)
        try write("shared/irrelevant.txt", "x", in: dst)
        try write("top.txt", "long-content", in: src)
        try write("top.txt", "k", in: dst)
        let plan = try await makeFlatPlan()
        XCTAssertEqual(entry(plan, "top.txt")?.action, .replace)
        XCTAssertEqual(plan.entries.count, 1)
    }

    func test_Plan_NoSubdirs_SourceOnlyDirStillCopyNew() async throws {
        try write("source-only/content.txt", "abc", in: src)
        let plan = try await makeFlatPlan()
        XCTAssertEqual(entry(plan, "source-only")?.action, .copyNew,
                       "Source-only folder is a top-level item")
        XCTAssertEqual(plan.skippedDirectoryCount, 0)
    }

    // MARK: SyncSession direction

    /// Scans (empty fixture folders, milliseconds) and waits for .plan —
    /// because of the phase guard, the switches only take effect there.
    @MainActor
    private func makePlanPhaseSession(direction: SyncDirection) async throws -> SyncSession {
        let session = SyncSession(leftURL: src, rightURL: dst, direction: direction)
        session.startScan()
        for _ in 0..<300 {
            if case .plan = session.phase { return session }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the scan never reached the plan phase")
        return session
    }

    @MainActor
    func test_Session_DirectionCheckboxesMapToScope() async throws {
        let session = try await makePlanPhaseSession(direction: .leftToRight)
        XCTAssertTrue(session.syncToRight)
        XCTAssertFalse(session.syncToLeft)
        XCTAssertEqual(session.scope, .oneWay(.leftToRight))
        session.setSyncToLeft(true)
        XCTAssertTrue(session.isBidirectional)
        XCTAssertEqual(session.scope, .both)
        session.cancel()
    }

    @MainActor
    func test_Session_LastActiveDirectionCannotBeDisabled() async throws {
        let session = try await makePlanPhaseSession(direction: .leftToRight)
        session.setSyncToRight(false)   // only active direction
        XCTAssertTrue(session.syncToRight, "The last active direction stays on")
        session.cancel()
    }

    @MainActor
    func test_Session_BidirectionalForcesDeletionsOff() async throws {
        let session = try await makePlanPhaseSession(direction: .leftToRight)
        session.setIncludeDeletions(true)
        XCTAssertTrue(session.includeDeletions)
        session.setSyncToLeft(true)   // → both directions
        XCTAssertFalse(session.includeDeletions, "\"Both\" mode disables deletion outright")
        session.setIncludeDeletions(true)
        XCTAssertFalse(session.includeDeletions, "Deletion stays locked in both-directions mode")
        session.cancel()
    }

    @MainActor
    func test_Session_MutatorsIgnoredOutsidePlanPhase() {
        // Right after init the phase is .scanning (no plan yet) —
        // the toggles must then change nothing (otherwise a call
        // during .running could cancel the sync).
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.setSyncToLeft(true)
        session.setDeepMode(true)
        session.setIncludeSubdirectories(false)
        XCTAssertFalse(session.syncToLeft)
        XCTAssertFalse(session.deepMode)
        XCTAssertTrue(session.includeSubdirectories)
        session.cancel()
    }

    // MARK: Both-directions mode (planner + executor)

    func test_Plan_Both_MissingSidesBecomeTwoDirections_NoDelete() async throws {
        try write("left-only.txt", "L", in: src)
        try write("right-only.txt", "R", in: dst)
        let plan = try await makePlan(scope: .both)
        XCTAssertEqual(entry(plan, "left-only.txt")?.action, .copyNew)
        XCTAssertEqual(entry(plan, "left-only.txt")?.direction, .leftToRight)
        XCTAssertEqual(entry(plan, "right-only.txt")?.action, .copyNew)
        XCTAssertEqual(entry(plan, "right-only.txt")?.direction, .rightToLeft)
        XCTAssertFalse(plan.entries.contains { $0.action == .deleteExtra },
                       "in \"Both\" mode there is no deletion")
    }

    func test_Plan_Both_Difference_IsDeselectedConflict() async throws {
        try write("both.txt", "long-left", in: src)
        try write("both.txt", "short", in: dst)
        let plan = try await makePlan(scope: .both)
        let conflict = entry(plan, "both.txt")
        XCTAssertEqual(conflict?.action, .conflict)
        XCTAssertEqual(conflict?.isSelected, false, "conflicts start deselected")
    }

    func test_Execute_Both_CopiesIntoBothDirections() async throws {
        try write("left-only.txt", "L-content", in: src)
        try write("right-only.txt", "R-content", in: dst)
        let plan = try await makePlan(scope: .both)
        let result = try await DirectorySynchronizer.execute(
            entries: plan.entries.filter(\.isSelected),
            left: src,
            right: dst,
            trash: { try FileManager.default.removeItem(at: $0) }
        )
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(
            try String(contentsOf: dst.appendingPathComponent("left-only.txt"), encoding: .utf8),
            "L-content"
        )
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("right-only.txt"), encoding: .utf8),
            "R-content"
        )
    }

    func test_Execute_ConflictChosenRightToLeft_ReplacesLeft() async throws {
        try write("both.txt", "left-old", in: src)
        try write("both.txt", "right-wins!", in: dst)
        var plan = try await makePlan(scope: .both)
        let index = plan.entries.firstIndex { $0.relativePath == "both.txt" }!
        plan.entries[index].direction = .rightToLeft
        plan.entries[index].isSelected = true
        let result = try await DirectorySynchronizer.execute(
            entries: plan.entries.filter(\.isSelected),
            left: src,
            right: dst,
            trash: { try FileManager.default.removeItem(at: $0) }
        )
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(
            try String(contentsOf: src.appendingPathComponent("both.txt"), encoding: .utf8),
            "right-wins!",
            "Chosen conflict direction ← replaces the left side"
        )
        XCTAssertEqual(
            try String(contentsOf: dst.appendingPathComponent("both.txt"), encoding: .utf8),
            "right-wins!",
            "the right side stays untouched"
        )
    }

    // MARK: Round-Trip

    func test_FullSync_MakesTreesEquivalent() async throws {
        try write("new.txt", "n", in: src)
        try write("different.txt", "long-content", in: src)
        try write("different.txt", "short", in: dst)
        try write("deep/nested/x.txt", "deeper content", in: src)
        try write("leftover.txt", "get rid of it", in: dst)

        let result = try await executeSelected(try await makePlan(), includeDeletions: true)
        XCTAssertEqual(result.failures.count, 0)

        // After the sync: another plan finds no more differences.
        let verify = try await makePlan(mode: .deep)
        XCTAssertTrue(verify.entries.isEmpty, "trees must be in sync after a full sync: \(verify.entries.map(\.relativePath))")
    }
}

// MARK: - Quick mode compares the modification date (ADR 0019)

/// An extension keeps the class body within the type-length limit; same file,
/// so the private fixtures stay reachable.
extension DirectorySynchronizerTests {
    private func setDate(_ rel: String, in base: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date],
                                              ofItemAtPath: base.appendingPathComponent(rel).path)
    }

    private var pastDate: Date { Date(timeIntervalSince1970: 1_600_000_000) }

    func test_Plan_Quick_SameSizeDifferentDate_IsReplace() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)
        try setDate("same.txt", in: src, pastDate.addingTimeInterval(3600))
        try setDate("same.txt", in: dst, pastDate)
        let plan = try await makePlan()
        let replaced = try XCTUnwrap(entry(plan, "same.txt"))
        XCTAssertEqual(replaced.action, .replace)
        XCTAssertTrue(replaced.isSelected, "preselected like \"Size differs\"")
        XCTAssertEqual(replaced.detail, String(localized: "Modified date differs"))
        XCTAssertEqual(replaced.byteCount, 3)
        XCTAssertEqual(plan.identicalCount, 0)
    }

    func test_Plan_Quick_SameSizeDateWithinTolerance_NoEntry() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)
        try setDate("same.txt", in: src, pastDate)
        try setDate("same.txt", in: dst, pastDate.addingTimeInterval(2))
        let plan = try await makePlan()
        XCTAssertNil(entry(plan, "same.txt"), "FAT/exFAT store two-second steps")
        XCTAssertEqual(plan.identicalCount, 1)
    }

    func test_Plan_Quick_DestinationNewerSameSize_NotesNewerSide() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)
        try setDate("same.txt", in: src, pastDate)
        try setDate("same.txt", in: dst, pastDate.addingTimeInterval(3600))
        let plan = try await makePlan()
        let replaced = try XCTUnwrap(entry(plan, "same.txt"))
        XCTAssertEqual(replaced.action, .replace)
        XCTAssertEqual(replaced.detail,
                       String(localized: "Modified date differs") + String(localized: " · destination is newer"))
        XCTAssertFalse(replaced.isSelected, "overwriting a newer file starts unticked, as the merge asks first (ADR 0020)")
    }

    func test_Plan_Both_SameSizeDifferentDate_IsDeselectedConflict() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "xyz", in: dst)
        try setDate("same.txt", in: src, pastDate.addingTimeInterval(3600))
        try setDate("same.txt", in: dst, pastDate)
        let plan = try await makePlan(scope: .both)
        let conflict = try XCTUnwrap(entry(plan, "same.txt"))
        XCTAssertEqual(conflict.action, .conflict)
        XCTAssertFalse(conflict.isSelected, "conflicts start deselected")
        XCTAssertEqual(conflict.detail,
                       String(localized: "Modified date differs") + String(localized: " · left is newer"))
    }

    /// Deep mode decides same-size pairs by hash alone: equal bytes are
    /// identical, whatever the dates say.
    func test_Plan_Deep_SameContentDifferentDate_NoEntry() async throws {
        try write("same.txt", "abc", in: src)
        try write("same.txt", "abc", in: dst)
        try setDate("same.txt", in: src, pastDate.addingTimeInterval(3600))
        try setDate("same.txt", in: dst, pastDate)
        let plan = try await makePlan(mode: .deep)
        XCTAssertNil(entry(plan, "same.txt"))
        XCTAssertEqual(plan.identicalCount, 1)
    }

    /// Round trip: the executor's `FileManager.copyItem` keeps the
    /// modification date, so a second quick plan finds nothing left to do.
    func test_Execute_CopyNewAndReplace_ThenQuickReplan_IsEmpty() async throws {
        try write("new.txt", "fresh", in: src)
        try setDate("new.txt", in: src, pastDate)
        try write("changed.txt", "AAAA", in: src)
        try write("changed.txt", "BBBB", in: dst)
        try setDate("changed.txt", in: src, pastDate.addingTimeInterval(3600))
        try setDate("changed.txt", in: dst, pastDate)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "new.txt")?.action, .copyNew)
        XCTAssertEqual(entry(plan, "changed.txt")?.action, .replace)

        let result = try await executeSelected(plan)
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("changed.txt"), encoding: .utf8), "AAAA")
        for (rel, expected) in [("new.txt", pastDate), ("changed.txt", pastDate.addingTimeInterval(3600))] {
            let copied = try FileManager.default.attributesOfItem(
                atPath: dst.appendingPathComponent(rel).path)[.modificationDate] as? Date
            XCTAssertEqual(try XCTUnwrap(copied).timeIntervalSince1970, expected.timeIntervalSince1970,
                           accuracy: 0.001, "\(rel): the copy keeps the source's modification date")
        }

        let replan = try await makePlan()
        XCTAssertTrue(replan.entries.isEmpty, "\(replan.entries.map(\.relativePath))")
        XCTAssertEqual(replan.identicalCount, 2)
    }

    /// The replaced version reaches the Trash under its real name: Finder
    /// hides the dot-prefixed backup name.
    func test_Execute_Replace_TrashesOldVersionUnderItsName() async throws {
        try write("f.txt", "NEW-from-src", in: src)
        try write("f.txt", "old", in: dst)
        let trashed = TrashedItems()
        let result = try await DirectorySynchronizer.execute(
            entries: try await makePlan().entries.filter(\.isSelected), left: src, right: dst,
            trash: { url in
                trashed.names.append(url.lastPathComponent)
                trashed.contents.append((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                try FileManager.default.removeItem(at: url)
            })
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(trashed.names, ["f.txt"])
        XCTAssertEqual(trashed.contents, ["old"])
        let hidden = try FileManager.default.contentsOfDirectory(atPath: dst.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(hidden, [], "no backup sibling or staging folder left")
    }
}

extension DirectorySynchronizerTests {
    /// A case-only replace ("Foo.txt" over "foo.txt") trashes the old version
    /// under its own spelling, not the source's.
    func test_Execute_CaseOnlyReplace_TrashKeepsTheOldSpelling() async throws {
        let caseSensitive = try dst.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames ?? false
        try XCTSkipIf(caseSensitive, "needs a case-insensitive volume")
        try write("Foo.txt", "NEW-content", in: src)
        try write("foo.txt", "old", in: dst)
        let trashed = TrashedItems()
        let result = try await DirectorySynchronizer.execute(
            entries: try await makePlan().entries.filter(\.isSelected), left: src, right: dst,
            trash: { url in
                trashed.names.append(url.lastPathComponent)
                try FileManager.default.removeItem(at: url)
            })
        XCTAssertEqual(result.failures.count, 0)
        XCTAssertEqual(trashed.names, ["foo.txt"])
    }
}

// MARK: - A case-only pair also compares its content
// (own staging names and folder replacement: SyncSafetyTests.swift)

extension DirectorySynchronizerTests {
    /// The planner's note for a case-only pair, from the same catalog key.
    private func spellingNote(_ mateName: String) -> String {
        String(localized: "Spelling differs (“\(mateName)”)")
    }

    /// "Report.txt" (3 B, older) over "report.txt" (18 B, one hour newer).
    private func writeCaseOnlyPairWithNewerDestination() throws {
        try write("Report.txt", "old", in: src)
        try write("report.txt", "a newer version 18", in: dst)
        try setDate("Report.txt", in: src, pastDate)
        try setDate("report.txt", in: dst, pastDate.addingTimeInterval(3600))
    }

    /// A case-only pair is compared like any other pair: the spelling note must
    /// not hide that the replacement overwrites the newer file.
    func test_Plan_CaseOnlyName_DifferentSize_NotesDestinationIsNewer() async throws {
        try writeCaseOnlyPairWithNewerDestination()
        let plan = try await makePlan()
        let replaced = try XCTUnwrap(entry(plan, "Report.txt"))
        XCTAssertEqual(replaced.action, .replace)
        XCTAssertEqual(replaced.detail, spellingNote("report.txt") + " · " + String(localized: "Size differs")
                       + String(localized: " · destination is newer"))
    }

    func test_Plan_Both_CaseOnlyName_DifferentSize_NotesRightIsNewer() async throws {
        try writeCaseOnlyPairWithNewerDestination()
        let plan = try await makePlan(scope: .both)
        let conflict = try XCTUnwrap(entry(plan, "Report.txt"))
        XCTAssertEqual(conflict.action, .conflict)
        XCTAssertFalse(conflict.isSelected)
        XCTAssertEqual(conflict.detail, spellingNote("report.txt") + " · " + String(localized: "Size differs")
                       + String(localized: " · right is newer"))
    }

    func test_Plan_CaseOnlySymlink_DifferentTarget_NotesTheTarget() async throws {
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("Link").path,
                                                   withDestinationPath: "one.txt")
        try FileManager.default.createSymbolicLink(atPath: dst.appendingPathComponent("link").path,
                                                   withDestinationPath: "two.txt")
        let plan = try await makePlan()
        let replaced = try XCTUnwrap(entry(plan, "Link"))
        XCTAssertEqual(replaced.action, .replace)
        XCTAssertEqual(replaced.detail, spellingNote("link") + " · " + String(localized: "Symlink target differs"))
    }

    /// A pure spelling difference stays one preselected replace with only the
    /// spelling note: the sync aligns the names.
    func test_Plan_CaseOnlyName_SameContent_StaysSpellingOnly() async throws {
        try write("Notes.txt", "abc", in: src)
        try write("notes.txt", "abc", in: dst)
        try setDate("Notes.txt", in: src, pastDate)
        try setDate("notes.txt", in: dst, pastDate)
        for mode in [SyncCompareMode.quick, .deep] {
            let plan = try await makePlan(mode: mode)
            let replaced = try XCTUnwrap(entry(plan, "Notes.txt"), "\(mode)")
            XCTAssertEqual(replaced.action, .replace, "\(mode)")
            XCTAssertTrue(replaced.isSelected, "\(mode)")
            XCTAssertEqual(replaced.detail, spellingNote("notes.txt"), "\(mode)")
        }
    }
}

/// What the injected Trash received, in order.
private final class TrashedItems {
    var names: [String] = []
    var contents: [String] = []
}

/// Regression tests for sync edge cases.
final class SyncEdgeCaseTests: XCTestCase {

    /// The nesting guard used to build the prefix as `srcPath + "/"`, which
    /// for the root folder produced "//" and never matched — a panel showing
    /// "/" slipped past the guard entirely.
    func test_SyncGuard_RootAsSource_DetectsNesting() {
        let message = SyncGuard.validate(
            source: URL(fileURLWithPath: "/"),
            destination: FileManager.default.temporaryDirectory)
        XCTAssertNotNil(message,
                        "root as the source MUST be rejected as nested")
    }

    func test_SyncGuard_DisjointFolders_StillAllowed() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("syncguard-\(UUID().uuidString)")
        let a = base.appendingPathComponent("a")
        let b = base.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        XCTAssertNil(SyncGuard.validate(source: a, destination: b))
    }

    /// One unreadable subfolder inside a source-only subtree must exclude
    /// that entry and produce a warning — not abort the whole plan.
    func test_MakePlan_UnreadableSubtree_WarnsInsteadOfThrowing() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-tolerant-\(UUID().uuidString)")
        let src = base.appendingPathComponent("src")
        let dst = base.appendingPathComponent("dst")
        let newDir = src.appendingPathComponent("only-here")
        let locked = newDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: newDir.appendingPathComponent("visible.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: base)
        }

        let plan = try await DirectorySynchronizer.makePlan(
            left: src, right: dst, scope: .oneWay(.leftToRight), mode: .quick)

        XCTAssertFalse(plan.readWarnings.isEmpty,
                       "an unreadable subfolder must appear as a warning")
    }
}
