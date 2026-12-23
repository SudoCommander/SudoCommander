import Darwin
import Combine
import SwiftUI
import XCTest
@testable import SudoCommander

/// Safety of the directory sync around its comparison:
/// - the app's own staging and backup names are never synchronized;
/// - a replacement that removes a destination folder, or overwrites a newer
///   destination file, starts unticked;
/// - destinations that change while the preview is open are left alone;
/// - locked and ACL-protected entries arrive with their protection, and names
///   keep their stored bytes.
///
/// Left = `src`, right = `dst`.
final class SyncSafetyTests: XCTestCase {
    private var root: URL!
    private var src: URL!
    private var dst: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncSafety-\(UUID().uuidString)")
        src = root.appendingPathComponent("src")
        dst = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Some fixtures carry a Finder lock or a "deny delete" ACL.
        POSIXFileSystem.makeRemovable(root)
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ rel: String, _ content: String, in base: URL) throws {
        let url = base.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func makePlan(scope: SyncScope = .oneWay(.leftToRight),
                          mode: SyncCompareMode = .quick) async throws -> SyncPlan {
        try await DirectorySynchronizer.makePlan(left: src, right: dst, scope: scope, mode: mode)
    }

    private func entry(_ plan: SyncPlan, _ rel: String) -> SyncEntry? {
        plan.entries.first { $0.relativePath == rel }
    }

    func test_Plan_VanishedSymlinkAfterEnumerationIsWarnedAndNeverOfferedAsAChange() async throws {
        // Progress at entry 50 is after both listings and before the link is compared.
        for n in 1...49 { try write("a-\(n)", "only left", in: src) }
        let lhs = src.appendingPathComponent("z-link"), rhs = dst.appendingPathComponent("z-link")
        try write("zz-good", "equal", in: src)
        try write("zz-good", "equal", in: dst)
        for mode in [SyncCompareMode.quick, .deep] {
            for removeBoth in [false, true] {
                try FileManager.default.createSymbolicLink(atPath: lhs.path, withDestinationPath: "zz-good")
                try FileManager.default.createSymbolicLink(atPath: rhs.path, withDestinationPath: "zz-good")
                let plan = try await DirectorySynchronizer.makePlan(left: src, right: dst, scope: .both, mode: mode) { note in
                    guard note == String(localized: "Comparing … \(50) entries checked") else { return }
                    do {
                        try FileManager.default.removeItem(at: lhs)
                        if removeBoth { try FileManager.default.removeItem(at: rhs) }
                    } catch { XCTFail("fixture: \(error)") }
                }
                XCTAssertNil(entry(plan, "z-link"), "no replacement or conflict on an unreadable link")
                XCTAssertEqual(plan.readWarnings.filter { $0.contains("z-link") }.count, 1)
                XCTAssertEqual(plan.identicalCount, 1, "only the unaffected zz-good pair was checked")
                XCTAssertNotNil(entry(plan, "a-1"))
                if !removeBoth { try FileManager.default.removeItem(at: rhs) }
            }
        }
    }

    /// Runs `entries` against a Trash that records the names it receives and
    /// removes the fixture, or refuses like a volume without one.
    private func execute(_ entries: [SyncEntry],
                         trashRefuses: Bool = false) async throws -> (result: SyncRunResult, trashed: [String]) {
        let log = TrashLog()
        let result = try await DirectorySynchronizer.execute(
            entries: entries, left: src, right: dst,
            trash: { url in
                if trashRefuses { throw CocoaError(.featureUnsupported) }
                log.names.append(url.lastPathComponent)
                try FileManager.default.removeItem(at: url)
            })
        return (result, log.names)
    }

    /// One entry can have two lines in the failure list, a kept copy and the
    /// error. Rows identified by the path would share one identity, and the
    /// list would show only one of them reliably.
    func test_FailureRows_AreIdentifiedByPosition_NotByPath() {
        let result = SyncRunResult(doneCount: 0, failures: [
            (path: "a.txt", message: "An incomplete copy remains"),
            (path: "a.txt", message: "no permission"),
            (path: "b.txt", message: "no permission")])

        XCTAssertEqual(result.failureRows.map(\.message), result.failures.map(\.message))
        XCTAssertEqual(result.failureRows.map(\.path), ["a.txt", "a.txt", "b.txt"])
        XCTAssertEqual(Set(result.failureRows.map(\.id)).count, 3, "every row has its own identity")
    }

    // MARK: Names that differ only in case

    /// "Report.txt" (3 B, older) on the left, "report.txt" (18 B, one hour newer) on the right.
    private func writeCaseOnlyPair(sameContent: Bool = false) throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try write("Report.txt", "old", in: src)
        try write("report.txt", sameContent ? "old" : "a newer version 18", in: dst)
        try FileManager.default.setAttributes([.modificationDate: past],
                                              ofItemAtPath: src.appendingPathComponent("Report.txt").path)
        try FileManager.default.setAttributes([.modificationDate: sameContent ? past : past.addingTimeInterval(3600)],
                                              ofItemAtPath: dst.appendingPathComponent("report.txt").path)
    }

    /// Two ways there is no source spelling to adopt: a pair with the same
    /// content counts as identical. As a conflict it came back after every run
    /// from right to left, and each run moved one more version to the Trash.
    func test_Plan_Both_CaseOnlyName_SameContent_IsIdentical() async throws {
        try writeCaseOnlyPair(sameContent: true)
        for mode in [SyncCompareMode.quick, .deep] {
            let plan = try await makePlan(scope: .both, mode: mode)
            XCTAssertEqual(plan.entries.map(\.relativePath), [], "\(mode)")
            XCTAssertEqual(plan.identicalCount, 1, "\(mode)")
            XCTAssertEqual(plan.readWarnings, [], "\(mode)")
        }
        // One way the sync still aligns the spelling.
        let oneWay = try await makePlan()
        XCTAssertEqual(entry(oneWay, "Report.txt")?.action, .replace)
    }

    /// A case-only conflict resolved from right to left gives the left file the
    /// right content and keeps the left spelling. The next scan must find
    /// nothing left to do.
    func test_Both_CaseOnlyConflict_RightToLeft_IsSettledAfterOneRun() async throws {
        try writeCaseOnlyPair()
        let plan = try await makePlan(scope: .both)
        var conflict = try XCTUnwrap(entry(plan, "Report.txt"))
        XCTAssertEqual(conflict.action, .conflict)
        conflict.direction = .rightToLeft
        conflict.isSelected = true

        let (result, trashed) = try await execute([conflict])

        XCTAssertEqual(result.doneCount, 1)
        XCTAssertEqual(result.failures.map(\.message), [])
        XCTAssertEqual(try String(contentsOf: src.appendingPathComponent("Report.txt"), encoding: .utf8),
                       "a newer version 18")
        XCTAssertEqual(trashed.count, 1, "one old version goes to the Trash")
        let after = try await makePlan(scope: .both, mode: .deep)
        XCTAssertEqual(after.entries.map(\.relativePath), [], "the same conflict must not come back")
        XCTAssertEqual(after.identicalCount, 1)
    }

    /// On a case-sensitive volume one relative path finds only one spelling. A
    /// pair that differs only in case is left out there and listed as a
    /// warning, a folder pair together with its content; nothing is planned
    /// for either name.
    func test_Plan_CaseSensitiveVolume_LeavesCaseOnlyPairsOut() async throws {
        try write("Readme.md", "left", in: src)
        try write("readme.md", "right, longer", in: dst)
        try write("Docs/only-left.txt", "x", in: src)
        try write("docs/only-right.txt", "y", in: dst)
        try write("plain.txt", "new", in: src)

        for scope in [SyncScope.oneWay(.leftToRight), .both] {
            let plan = try await DirectorySynchronizer.makePlan(
                left: src, right: dst, scope: scope, mode: .quick, caseSensitiveNames: true)
            XCTAssertEqual(plan.entries.map(\.relativePath), ["plain.txt"], "\(scope)")
            XCTAssertEqual(plan.readWarnings.count, 2, "\(scope): \(plan.readWarnings)")
            let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
            XCTAssertTrue(plan.readWarnings.contains { $0.hasPrefix("Docs: ") && $0.contains(german ? "„docs“" : "“docs”") },
                          "\(scope): \(plan.readWarnings)")
            XCTAssertTrue(plan.readWarnings.contains {
                $0.hasPrefix("Readme.md: ") && $0.contains(german ? "„readme.md“" : "“readme.md”")
            },
                          "\(scope): \(plan.readWarnings)")
        }
        // The same folders on a volume that ignores case: the pair is planned.
        let insensitive = try await DirectorySynchronizer.makePlan(
            left: src, right: dst, scope: .oneWay(.leftToRight), mode: .quick, caseSensitiveNames: false)
        XCTAssertEqual(entry(insensitive, "Readme.md")?.action, .replace)
        XCTAssertEqual(insensitive.readWarnings, [])
    }

    func test_Plan_ExactCaseTwins_AlignsEachPairAndNeverCollapsesTwoOntoOne() async throws {
        let volume = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let left = volume.appendingPathComponent("a")
        let right = volume.appendingPathComponent("b")
        for root in [left, right] {
            try write("Foo", "same", in: root)
            try write("foo", root == left ? "left" : "longer right", in: root)
        }
        for scope in [SyncScope.oneWay(.leftToRight), .oneWay(.rightToLeft), .both] {
            let plan = try await DirectorySynchronizer.makePlan(left: left, right: right, scope: scope, mode: .deep)
            XCTAssertEqual(plan.entries.map(\.relativePath), ["foo"])
            XCTAssertEqual(plan.identicalCount, 1)
            XCTAssertEqual(plan.readWarnings, [])
        }

        let insensitive = try TestDiskVolume.mount(format: "APFS", for: self)
        let target = insensitive.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for existing in [false, true] {
            if existing { try write("Foo", "existing target", in: target) }
            for scope in [SyncScope.oneWay(.leftToRight), .oneWay(.rightToLeft), .both] {
                let plan = try await DirectorySynchronizer.makePlan(left: left, right: target, scope: scope, mode: .deep)
                XCTAssertTrue(plan.entries.isEmpty, "no overwrite or deletion for an ambiguous group: \(plan.entries)")
                XCTAssertFalse(plan.readWarnings.isEmpty)
            }
        }
    }

    func test_WholeFolderWithDeepCaseTwins_IsNotOfferedForAnIncompatibleVolume() async throws {
        let sensitive = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let ordinary = try TestDiskVolume.mount(format: "APFS", for: self)
        let source = sensitive.appendingPathComponent("source")
        let target = ordinary.appendingPathComponent("target")
        try write("keep", "untouched", in: target)
        for name in ["new", "replace"] {
            try write("\(name)/inner/Foo", "upper", in: source)
            try write("\(name)/inner/foo", "different", in: source)
        }
        try write("replace", "old", in: target)
        for reverse in [false, true] {
            let left = reverse ? target : source, right = reverse ? source : target
            for scope in [SyncScope.oneWay(reverse ? .rightToLeft : .leftToRight), .both] {
                let plan = try await DirectorySynchronizer.makePlan(left: left, right: right, scope: scope, mode: .deep)
                XCTAssertFalse(plan.entries.contains { ["new", "replace"].contains($0.relativePath) })
                for path in ["new", "replace"] {
                    XCTAssertTrue(plan.readWarnings.contains { $0.hasPrefix(path + ":") && $0.contains("Foo") && $0.contains("foo") })
                }
            }
        }
        let sameRules = sensitive.appendingPathComponent("compatible")
        try FileManager.default.createDirectory(at: sameRules, withIntermediateDirectories: true)
        let plan = try await DirectorySynchronizer.makePlan(left: source, right: sameRules, scope: .both, mode: .deep)
        XCTAssertEqual(Set(plan.entries.map(\.relativePath)), ["new", "replace"])
        XCTAssertTrue(plan.readWarnings.isEmpty)
    }

    func test_Execute_RejectsDeepCaseTwinsAddedAfterPreviewBeforeMovingTheOldDestination() async throws {
        let sensitive = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let ordinary = try TestDiskVolume.mount(format: "APFS", for: self)
        src = sensitive.appendingPathComponent("source")
        dst = ordinary.appendingPathComponent("target")
        try write("replace/inner/Foo", "upper", in: src)
        try write("replace", "untouched", in: dst)
        let entries = try await makePlan().entries
        XCTAssertEqual(entries.map(\.relativePath), ["replace"])
        try write("replace/inner/foo", "lower", in: src)
        let (result, trashed) = try await execute(entries)
        XCTAssertEqual(result.doneCount, 0)
        XCTAssertTrue(result.failures.contains { $0.message.contains("Foo") && $0.message.contains("foo") })
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("replace"), encoding: .utf8), "untouched")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst.path), ["replace"])
    }

    // MARK: Own staging and backup names

    func test_SyncNameExclusions_UnknownOrSensitive_DistinguishesExactFromAmbiguous() {
        let twins: Set<String> = ["Foo", "foo"]
        for other in [Set<String>(), ["Foo"], twins] {
            let safe = DirectorySynchronizer.syncNameExclusions(source: twins, target: other,
                                                                sourceSensitive: true, targetSensitive: true, prefix: "")
            XCTAssertTrue(safe.names.isEmpty)
            let unknown = DirectorySynchronizer.syncNameExclusions(source: twins, target: other,
                                                                   sourceSensitive: true, targetSensitive: nil, prefix: "")
            XCTAssertEqual(unknown.names, twins)
        }
    }

    /// Where the Trash refuses (SMB, NFS), the replaced version stays as a hidden
    /// `.sync-backup-…` sibling, named in the failure list. No later scan may
    /// copy it to the other side or offer it for deletion.
    func test_Plan_KeptSyncBackup_IsNeverSynchronized() async throws {
        try write("f.txt", "NEW-long-enough", in: src)
        try write("f.txt", "old", in: dst)
        let (result, _) = try await execute(try await makePlan().entries.filter(\.isSelected), trashRefuses: true)
        XCTAssertEqual(result.failures.count, 1, "the kept backup is named")
        let kept = try FileManager.default.contentsOfDirectory(atPath: dst.path).filter { $0.hasPrefix(".sync-backup-") }
        XCTAssertEqual(kept.count, 1)
        for scope in [SyncScope.both, .oneWay(.leftToRight), .oneWay(.rightToLeft)] {
            let plan = try await makePlan(scope: scope)
            XCTAssertFalse(plan.entries.contains { $0.relativePath.contains(".sync-backup-") },
                           "\(scope): \(plan.entries.map { "\($0.action) \($0.relativePath)" })")
        }
    }

    /// A folder that exists on one side only is copied as a whole (`copyItem`),
    /// past the scan's filter. Own artifacts inside it, such as a kept backup,
    /// are removed from the copy; the source keeps them.
    func test_Execute_NewFolder_LeavesNestedOwnArtifactsOut() async throws {
        try write("new/data.txt", "data", in: src)
        try write("new/.sync-backup-1A2B3C4D-old.txt", "kept backup", in: src)
        try write("new/deeper/\(FileOperationService.temporarySiblingName(for: "x.txt"))", "staging", in: src)
        let plan = try await makePlan()
        let (result, _) = try await execute(plan.entries.filter(\.isSelected))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: dst.appendingPathComponent("new/data.txt").path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dst.appendingPathComponent("new").path).sorted(),
                       ["data.txt", "deeper"], "no backup travels along")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dst.appendingPathComponent("new/deeper").path), [])
        XCTAssertTrue(fm.fileExists(atPath: src.appendingPathComponent("new/.sync-backup-1A2B3C4D-old.txt").path),
                      "the source is untouched")
    }

    /// A folder of the copy that cannot be read hides its contents from the
    /// filter, because the enumerator skips it silently. The entry fails
    /// instead of publishing the copy unchecked.
    func test_RemoveOwnArtifacts_UnreadableSubfolder_Throws() throws {
        let copy = root.appendingPathComponent(".sync-tmp-1A2B3C4D-new")
        try write("deeper/.sync-backup-1A2B3C4D-old.txt", "kept backup", in: copy)
        let deeper = copy.appendingPathComponent("deeper")
        XCTAssertEqual(chmod(deeper.path, 0), 0)
        defer { _ = chmod(deeper.path, 0o755) }
        XCTAssertThrowsError(try DirectorySynchronizer.removeOwnArtifacts(inCopy: copy))
    }

    /// A copy whose kind cannot be read must not pass as a file and be
    /// published unchecked. The error fails the entry.
    func test_RemoveOwnArtifacts_KindCannotBeRead_Throws() throws {
        let parent = root.appendingPathComponent("locked-parent")
        let copy = parent.appendingPathComponent(".sync-tmp-1A2B3C4D-new")
        try write("x/.sync-backup-1A2B3C4D-old.txt", "kept backup", in: copy)
        XCTAssertEqual(chmod(parent.path, 0), 0)
        defer { _ = chmod(parent.path, 0o755) }
        XCTAssertThrowsError(try DirectorySynchronizer.removeOwnArtifacts(inCopy: copy))
    }

    /// An own artifact that is a file must not hide the next folder from the
    /// cleanup: `skipDescendants()` after a file acts on the next folder the
    /// enumerator enters, so the artifacts inside it were published (see the
    /// matching-link note in `DirectoryLister`).
    func test_RemoveOwnArtifacts_FileArtifactDoesNotHideTheNextFolder() throws {
        let copy = root.appendingPathComponent(".sync-tmp-1A2B3C4D-new")
        for index in 1...6 {
            try write(".sudocommander-leftover-\(index)", "staged", in: copy)
            try write("folder\(index)/.sudocommander-inner", "staged", in: copy)
            try write("folder\(index)/keep.txt", "user data", in: copy)
        }
        try DirectorySynchronizer.removeOwnArtifacts(inCopy: copy)
        let remaining = FileManager.default.enumerator(atPath: copy.path)?.allObjects as? [String] ?? []
        XCTAssertEqual(remaining.filter { ($0 as NSString).lastPathComponent.hasPrefix(".sudocommander-") }, [],
                       "every own artifact is removed")
        XCTAssertEqual(remaining.filter { $0.hasSuffix("keep.txt") }.count, 6, "the user's files stay")
    }

    /// The other staging names are skipped too, on either side. A user's file
    /// that only looks similar is still synchronized.
    func test_Plan_OwnStagingNames_AreSkipped_LookAlikesAreNot() async throws {
        try write(".sync-tmp-1A2B3C4D-a.txt", "crash leftover", in: src)
        try write(FileOperationService.temporarySiblingName(for: "b.txt"), "copy leftover", in: src)
        try write(FileOperationService.temporarySiblingName(for: "c.txt"), "copy leftover", in: dst)
        try write(".sudocommander-trash-\(UUID().uuidString)/d.txt", "kept for the Trash", in: dst)
        try write(".sync-backup-notes.txt", "the user's own file", in: src)
        let plan = try await makePlan()
        XCTAssertEqual(plan.entries.map(\.relativePath), [".sync-backup-notes.txt"])
    }

    // MARK: An empty plan with exclusions

    /// A plan without entries is "in sync" only if the scan left nothing out.
    /// With an excluded area the sheet showed the green "Directories are in
    /// sync" and never the warning, which sat in the list view alone.
    @MainActor
    func test_Session_EmptyPlanWithAnExcludedArea_IsNotInSync() async throws {
        func scanned() async throws -> SyncSession {
            let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
            session.startScan()
            for _ in 0..<300 {
                if case .plan = session.phase { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard case .plan = session.phase else { throw CocoaError(.fileReadUnknown) }
            return session
        }
        try write("same.txt", "x", in: src)
        try write("same.txt", "x", in: dst)
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        for base in [src!, dst!] {
            try FileManager.default.setAttributes([.modificationDate: past],
                                                  ofItemAtPath: base.appendingPathComponent("same.txt").path)
        }
        let complete = try await scanned()
        XCTAssertTrue(complete.visibleEntries.isEmpty)
        XCTAssertTrue(complete.isInSync)

        // A shared folder the scan cannot read: excluded with a warning.
        try write("locked/a.txt", "left", in: src)
        try write("locked/a.txt", "right, different", in: dst)
        XCTAssertEqual(chmod(src.appendingPathComponent("locked").path, 0), 0)
        let partial = try await scanned()
        XCTAssertTrue(partial.visibleEntries.isEmpty, "nothing is planned for the unreadable folder")
        XCTAssertEqual(partial.readWarnings.count, 1)
        XCTAssertFalse(partial.isInSync, "an excluded area must not count as in sync")
    }

    // MARK: Replacing a destination folder

    /// "All" must not select a replacement that removes a destination folder:
    /// the planner leaves it deselected on purpose (folder protection).
    @MainActor
    func test_Session_SelectAll_KeepsFolderReplacementDeselected() async throws {
        try write("thing", "now a file", in: src)
        try write("thing/keep.txt", "folder content", in: dst)
        try write("new.txt", "n", in: src)
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.startScan()
        for _ in 0..<300 {
            if case .plan = session.phase { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .plan = session.phase else { return XCTFail("the scan never reached the plan phase") }
        let index = try XCTUnwrap(session.entries.firstIndex { $0.relativePath == "thing" })
        XCTAssertFalse(session.entries[index].isSelected)
        session.setAllSelected(false)
        session.setAllSelected(true)
        XCTAssertEqual(session.selectedEntries.map(\.relativePath), ["new.txt"])
        XCTAssertFalse(session.entries[index].isSelected, "replacing a folder stays an individual opt-in")
        session.entries[index].isSelected = true   // the row's own checkbox
        XCTAssertTrue(session.selectedEntries.contains { $0.relativePath == "thing" })
        session.setAllSelected(false)
        XCTAssertTrue(session.selectedEntries.isEmpty, "\"None\" clears it again")
        session.cancel()
    }

    /// The destination is the side the entry runs into; for a conflict, the side
    /// the user picks. `replacesDestinationFolder` follows that direction.
    func test_Entry_ReplacesDestinationFolder_FollowsTheDirection() async throws {
        try write("thing", "file on the left", in: src)
        try write("thing/keep.txt", "folder on the right", in: dst)
        let bothPlan = try await makePlan(scope: .both)
        var conflict = try XCTUnwrap(entry(bothPlan, "thing"))
        XCTAssertEqual(conflict.action, .conflict)
        XCTAssertTrue(conflict.replacesDestinationFolder, "→ puts the left file over the right folder")
        conflict.direction = .rightToLeft
        XCTAssertFalse(conflict.replacesDestinationFolder, "← puts the right folder over the left file")

        let leftwardPlan = try await makePlan(scope: .oneWay(.rightToLeft))
        let leftward = try XCTUnwrap(entry(leftwardPlan, "thing"))
        XCTAssertFalse(leftward.replacesDestinationFolder)
        XCTAssertTrue(leftward.isSelected, "a folder over a file stays preselected")
    }

    // MARK: Destinations that change after the comparison

    /// Replaces the destination entry `name` by a folder holding `keep.txt`, as a
    /// user or an app might while the preview is open.
    private func turnIntoFolder(_ name: String, in base: URL) throws {
        try FileManager.default.removeItem(at: base.appendingPathComponent(name))
        try write("\(name)/keep.txt", "added after the comparison", in: base)
    }

    /// A planned file that became a folder while the preview was open is left
    /// alone: replacing it would trash a folder nobody reviewed.
    func test_Execute_Replace_DestinationBecameFolder_IsSkipped() async throws {
        try write("x", "new version", in: src)
        try write("x", "old", in: dst)
        let plan = try await makePlan()
        XCTAssertEqual(entry(plan, "x")?.action, .replace)
        try turnIntoFolder("x", in: dst)

        let (result, trashed) = try await execute(plan.entries.filter(\.isSelected))

        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.map(\.path), ["x"])
        XCTAssertEqual(result.failures.first?.message, String(localized:
            "Folder changed since comparison: \("x"). Compare again before synchronizing."))
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("x/keep.txt"), encoding: .utf8),
                       "added after the comparison")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst.path).filter { $0.hasPrefix(".") }, [],
                       "no temp copy left")
    }

    func test_Execute_DeleteExtra_DestinationBecameFolder_IsSkipped() async throws {
        try write("x", "only in the destination", in: dst)
        var entries = try await makePlan().entries
        XCTAssertEqual(entries.map(\.action), [.deleteExtra])
        for index in entries.indices { entries[index].isSelected = true }
        try turnIntoFolder("x", in: dst)

        let (result, trashed) = try await execute(entries)

        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.map(\.path), ["x"])
        XCTAssertEqual(trashed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("x/keep.txt").path))
    }

    // MARK: Newer destination files (ADR 0020)

    private func setModified(_ rel: String, in base: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date],
                                              ofItemAtPath: base.appendingPathComponent(rel).path)
    }

    /// A one-way replacement over a destination file more than two seconds newer
    /// starts unticked, as the F5 merge asks before it overwrites a newer file.
    /// A newer source, or dates within the tolerance, stay preselected.
    func test_Plan_ReplacementOfNewerDestination_StartsDeselected() async throws {
        let now = Date()
        try write("newer-dst.txt", "older source, longer", in: src)
        try write("newer-dst.txt", "newer", in: dst)
        try setModified("newer-dst.txt", in: src, now.addingTimeInterval(-3600))
        try setModified("newer-dst.txt", in: dst, now)
        try write("newer-src.txt", "newer source, longer", in: src)
        try write("newer-src.txt", "older", in: dst)
        try setModified("newer-src.txt", in: dst, now.addingTimeInterval(-3600))
        try write("close.txt", "nearly the same time", in: src)
        try write("close.txt", "close", in: dst)
        try setModified("close.txt", in: src, now)
        try setModified("close.txt", in: dst, now.addingTimeInterval(1))
        let plan = try await makePlan()

        let overNewer = try XCTUnwrap(entry(plan, "newer-dst.txt"))
        XCTAssertEqual(overNewer.action, .replace)
        XCTAssertFalse(overNewer.isSelected, "overwriting a newer file is an individual opt-in")
        XCTAssertEqual(overNewer.detail, String(localized: "Size differs") + String(localized: " · destination is newer"))
        XCTAssertEqual(entry(plan, "newer-src.txt")?.isSelected, true, "a newer source stays preselected")
        let close = try XCTUnwrap(entry(plan, "close.txt"))
        XCTAssertTrue(close.isSelected, "one second is within the tolerance")
        XCTAssertEqual(close.detail, String(localized: "Size differs"))
    }

    /// Deep mode also names a newer destination ("Content differs · destination
    /// is newer") and leaves the replacement unticked.
    func test_Plan_DeepMode_NewerDestination_SaysSoAndStartsDeselected() async throws {
        try write("same.txt", "AAAA", in: src)
        try write("same.txt", "BBBB", in: dst)
        try setModified("same.txt", in: src, Date().addingTimeInterval(-3600))
        let plan = try await makePlan(mode: .deep)
        let replace = try XCTUnwrap(entry(plan, "same.txt"))
        XCTAssertEqual(replace.detail, String(localized: "Content differs") + String(localized: " · destination is newer"))
        XCTAssertFalse(replace.isSelected)
    }

    /// A spelling-only replacement in deep mode (same bytes) still trashes the
    /// destination file. Over a newer one it says so and starts unticked.
    func test_Plan_DeepMode_SpellingOnlyOverNewerFile_StartsDeselected() async throws {
        try write("Notes.txt", "same bytes", in: src)
        try write("notes.txt", "same bytes", in: dst)
        try setModified("Notes.txt", in: src, Date().addingTimeInterval(-3600))
        let plan = try await makePlan(mode: .deep)
        let replace = try XCTUnwrap(plan.entries.first)
        XCTAssertEqual(plan.entries.count, 1)
        XCTAssertEqual(replace.action, .replace)
        XCTAssertFalse(replace.isSelected)
        XCTAssertTrue(replace.detail.hasSuffix(String(localized: " · destination is newer")), replace.detail)
    }

    /// "All" ticks a replacement over a newer file. Unlike one that removes a
    /// destination folder, it stays a bulk choice.
    @MainActor
    func test_Session_SelectAll_TicksReplacementOfNewerDestination() async throws {
        try write("f.txt", "older source, longer", in: src)
        try write("f.txt", "newer", in: dst)
        try setModified("f.txt", in: src, Date().addingTimeInterval(-3600))
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.startScan()
        for _ in 0..<300 {
            if case .plan = session.phase { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .plan = session.phase else { return XCTFail("the scan never reached the plan phase") }
        XCTAssertTrue(session.selectedEntries.isEmpty)
        session.setAllSelected(true)
        XCTAssertEqual(session.selectedEntries.map(\.relativePath), ["f.txt"])
        session.cancel()
    }

    // MARK: Protected entries and exact names

    private let lockFlag = UInt32(UF_IMMUTABLE)

    private func lock(_ rel: String, in base: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(chflags(base.appendingPathComponent(rel).path, lockFlag), 0, "fixture locked",
                       file: file, line: line)
    }

    private func isLocked(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & lockFlag != 0
    }

    private func aclText(_ url: URL) -> String {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return "" }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return "" }
        defer { acl_free(UnsafeMutableRawPointer(text)) }
        return String(cString: text)
    }

    private static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// The executor's own hidden siblings left in `folder`.
    private func leftovers(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".sync-") }
    }

    /// A Finder-locked file arrives locked. The final rename of its locked temp
    /// copy failed with EPERM and left that copy behind.
    func test_Execute_LockedNewFile_ArrivesLocked() async throws {
        try write("locked.txt", "locked content", in: src)
        lock("locked.txt", in: src)
        let (result, _) = try await execute(try await makePlan().entries.filter(\.isSelected))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        let copy = dst.appendingPathComponent("locked.txt")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "locked content")
        XCTAssertTrue(isLocked(copy), "the copy keeps the lock, as in the Finder")
        XCTAssertEqual(leftovers(in: dst), [])
    }

    /// A folder with the ACL macOS puts on ~/Documents ("everyone deny delete")
    /// arrives with that ACL. Renaming its staged copy failed with EACCES.
    func test_Execute_FolderWithDeleteDenial_ArrivesWithIt() async throws {
        try write("Documents/a.txt", "a", in: src)
        let documents = src.appendingPathComponent("Documents").path
        XCTAssertEqual(Self.run("/bin/chmod", ["+a", "group:everyone deny delete", documents]), 0)
        let (result, _) = try await execute(try await makePlan().entries.filter(\.isSelected))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        let copy = dst.appendingPathComponent("Documents")
        XCTAssertEqual(try String(contentsOf: copy.appendingPathComponent("a.txt"), encoding: .utf8), "a")
        XCTAssertTrue(aclText(copy).contains("deny"), "the copy keeps the ACL: \(aclText(copy))")
        XCTAssertEqual(leftovers(in: dst), [])
    }

    /// A locked source replacing an older destination file arrives locked. The
    /// old version goes to the Trash under its real name.
    func test_Execute_ReplaceByLockedSource_ArrivesLocked() async throws {
        try write("f.txt", "NEW-long-enough", in: src)
        lock("f.txt", in: src)
        try write("f.txt", "old", in: dst)
        try setModified("f.txt", in: dst, Date().addingTimeInterval(-3600))
        let (result, trashed) = try await execute(try await makePlan().entries.filter(\.isSelected))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        let copy = dst.appendingPathComponent("f.txt")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "NEW-long-enough")
        XCTAssertTrue(isLocked(copy))
        XCTAssertEqual(trashed, ["f.txt"])
        XCTAssertEqual(leftovers(in: dst), [])
    }

    /// An entry that fails after its temp copy was made removes that copy, also
    /// when the copy carries the source's lock. No hidden, locked `.sync-tmp-…`
    /// may stay in the destination.
    func test_Execute_FailedLockedEntry_LeavesNoTempCopy() async throws {
        try write("locked.txt", "locked content", in: src)
        lock("locked.txt", in: src)
        let plan = try await makePlan()
        try write("locked.txt", "created meanwhile", in: dst)
        let (result, _) = try await execute(plan.entries.filter(\.isSelected))
        XCTAssertEqual(result.failures.map(\.path), ["locked.txt"])
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("locked.txt"), encoding: .utf8),
                       "created meanwhile", "an entry created meanwhile is never replaced")
        XCTAssertEqual(leftovers(in: dst), [], "the locked temp copy is removed")
    }

    /// Cancelling while an entry is being copied removes its temp copy, a locked
    /// one included. `removeItem` alone refuses a locked copy.
    func test_Execute_CancelledDuringLockedEntry_LeavesNoTempCopy() async throws {
        try write("locked.txt", "locked content", in: src)
        lock("locked.txt", in: src)
        let entries = try await makePlan().entries.filter(\.isSelected)
        let left: URL = src, right: URL = dst
        let normalCopy = DirectorySynchronizer.StagingIO().copy
        let io = DirectorySynchronizer.StagingIO(copy: { from, temp in
            try normalCopy(from, temp)
            XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
            withUnsafeCurrentTask { $0?.cancel() }  // after the copy, before publishing it
        })
        let run = Task {
            try await DirectorySynchronizer.execute(
                entries: entries, left: left, right: right,
                trash: { _ in XCTFail("a new file trashes nothing") },
                stagingIO: io)
        }
        do {
            _ = try await run.value
            XCTFail("a cancelled run throws")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("locked.txt").path))
        XCTAssertEqual(leftovers(in: dst), [], "the locked temp copy is removed on cancel as well")
    }

    func test_CancelKeepsCompletedCountAndEarlierBackupAtBothEntryBoundaries() async throws {
        for cancelAtTrash in [true, false] {
            let sub = cancelAtTrash ? "between" : "inside"
            let left = src.appendingPathComponent(sub), right = dst.appendingPathComponent(sub)
            try write("a.txt", "new longer data", in: left)
            try write("a.txt", "old", in: right)
            try write("b.txt", "later", in: left)
            let plan = try await DirectorySynchronizer.makePlan(left: left, right: right, scope: .oneWay(.leftToRight), mode: .quick)
            let run = Task {
                try await DirectorySynchronizer.execute(entries: plan.entries.sorted { $0.relativePath < $1.relativePath },
                    left: left, right: right, trash: { _ in
                        if cancelAtTrash { withUnsafeCurrentTask { $0?.cancel() } }
                        throw CocoaError(.featureUnsupported)
                    }, progress: { _, _, _, current in
                        if !cancelAtTrash, current == "b.txt" { withUnsafeCurrentTask { $0?.cancel() } }
                    })
            }
            let outcome = await run.result
            let backup = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: right.path).first { $0.hasPrefix(".sync-backup-") })
            XCTAssertEqual(try String(contentsOf: right.appendingPathComponent(backup), encoding: .utf8), "old")
            XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("a.txt"), encoding: .utf8), "new longer data")
            XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("b.txt").path))
            guard case .success(let result) = outcome else { XCTFail("the recovery report must survive cancellation"); continue }
            XCTAssertTrue(result.wasCancelled)
            XCTAssertEqual(result.completionHeading, String(localized: "Cancelled — entries already synchronized remain in place."))
            XCTAssertEqual(result.doneCount, 1)
            XCTAssertTrue(result.failureRows.contains { $0.path == "a.txt" && $0.message.contains(backup) })
        }
    }

    func test_CancelledStagingReportsActualLeftoverAlongsideEarlierFailure() async throws {
        try write("a", "first", in: src)
        try write("b", "second", in: src)
        let plan = try await makePlan()
        try write("a", "appeared after preview", in: dst)
        let io = DirectorySynchronizer.StagingIO(copy: { from, temp in
            try FileManager.default.copyItem(at: from, to: temp)
            if from.lastPathComponent == "b" { throw CancellationError() }
        }, remove: { temp in
            if temp.lastPathComponent.hasSuffix("-b"), FileManager.default.fileExists(atPath: temp.path) { return temp.path }
            try? FileManager.default.removeItem(at: temp)
            return nil
        })
        let outcome = try await DirectorySynchronizer.execute(entries: plan.entries.sorted { $0.relativePath < $1.relativePath },
                                                              left: src, right: dst, stagingIO: io)
        let kept = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: dst, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".sync-tmp-") })
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "second")
        XCTAssertEqual(outcome.doneCount, 0)
        XCTAssertTrue(outcome.wasCancelled)
        XCTAssertEqual(outcome.failureRows.map(\.path), ["a", "b"])
        XCTAssertTrue(outcome.failureRows.last?.message.contains(kept.lastPathComponent) == true)
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("a"), encoding: .utf8), "appeared after preview")
    }

    func test_OrdinaryFailureOnLastEntryAlsoRetainsTheObservedCancellation() async throws {
        try write("last", "source", in: src)
        let plan = try await makePlan()
        let left = try XCTUnwrap(src), right = try XCTUnwrap(dst)
        let io = DirectorySynchronizer.StagingIO(copy: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw CocoaError(.fileReadNoPermission)
        })
        let run = Task { try await DirectorySynchronizer.execute(entries: plan.entries, left: left, right: right, stagingIO: io) }
        let partial = try await run.value
        XCTAssertTrue(partial.wasCancelled)
        XCTAssertEqual(partial.doneCount, 0)
        XCTAssertEqual(partial.failureRows.map(\.path), ["last"])
        XCTAssertEqual(partial.completionHeading, String(localized: "Cancelled — no entries were fully synchronized."))
    }

    @MainActor
    func test_SyncSessionPublishesPartialCancellationOnceWithCountAndRecoveryRows() async throws {
        for name in ["a", "b", "c"] { try write(name, "source", in: src) }
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.startScan()
        for _ in 0..<300 {
            if case .plan = session.phase { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .plan = session.phase else { return XCTFail("plan not produced") }
        let order = session.selectedEntries.map(\.relativePath)
        XCTAssertEqual(order.count, 3)
        guard order.count == 3 else { return }
        try write(order[1], "appeared after preview", in: dst)
        let watch = session.$phase.sink { phase in
            if case .running(_, _, _, let current) = phase, current == order[2] { session.cancel() }
        }
        defer { watch.cancel() }
        var completed = 0
        session.onFinished = { completed += 1 }
        session.run()
        for _ in 0..<300 where completed == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .finished(let result) = session.phase else { return XCTFail("missing partial sync report") }
        XCTAssertTrue(result.wasCancelled)
        XCTAssertEqual(result.doneCount, 1)
        XCTAssertEqual(result.failureRows.map(\.path), [order[1]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent(order[2]).path))
        XCTAssertEqual(completed, 1)
        XCTAssertFalse(session.isCancelling)
    }

    /// A synced name keeps the source's bytes. Renamed through `FileManager`,
    /// "Äpfel.txt" arrived decomposed ("A" + U+0308).
    func test_Execute_NewFile_KeepsPrecomposedName() async throws {
        let name = "\u{00C4}pfel.txt"
        try POSIXFileSystem.createFile(in: src, name: name, contents: Data("apfel".utf8))
        let (result, _) = try await execute(try await makePlan().entries.filter(\.isSelected))
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        let stored = Array(POSIXFileSystem.storedNames(in: dst).values)
        XCTAssertTrue(stored.contains { $0.unicodeScalars.elementsEqual(name.unicodeScalars) },
                      "stored: \(stored.map { $0.unicodeScalars.map { String($0.value, radix: 16) } })")
    }

    @MainActor
    func test_SyncSheet_AccessibilityNamesDirectionsAndConflictChoices() async throws {
        try write("item.txt", "left", in: src)
        try write("item.txt", "right", in: dst)
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.startScan()
        for _ in 0..<300 where session.phase != .plan { try await Task.sleep(for: .milliseconds(10)) }
        session.setSyncToLeft(true)
        for _ in 0..<300 where session.phase != .plan { try await Task.sleep(for: .milliseconds(10)) }
        let conflict = try XCTUnwrap(session.conflictEntries.first)
        let sheet = SyncSheetView(session: session, onClose: {})
        // The native List does not materialize its rows in a hidden window.
        let host = NSHostingView(rootView: VStack {
            sheet.header
            sheet.conflictRow(conflict)
        }.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        var directions = [String]()
        var groups = [String]()
        var choices = [String]()
        var images = [String]()
        func visit(_ element: Any, depth: Int) {
            guard depth < 14 else { return }
            let item = element as AnyObject
            let role = item.accessibilityRole?()
            let name = item.accessibilityLabel?() ?? item.accessibilityTitle?() ?? ""
            if role == .checkBox || role == .button { directions.append(name) }
            if role == .group { groups.append(name) }
            if role == .radioButton { choices.append(name) }
            if role == .image { images.append(name) }
            for child in item.accessibilityChildren?() ?? [] { visit(child, depth: depth + 1) }
        }
        visit(host, depth: 0)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let toRight = german ? "Nach rechts synchronisieren (links ist Quelle)" : "Synchronize to the right (left is source)"
        let toLeft = german ? "Nach links synchronisieren (rechts ist Quelle)" : "Synchronize to the left (right is source)"
        XCTAssertTrue(directions.contains(toRight), "\(directions)")
        XCTAssertTrue(directions.contains(toLeft), "\(directions)")
        XCTAssertTrue(groups.contains(german ? "Konflikt · item.txt" : "Conflict · item.txt"), "\(groups)")
        XCTAssertTrue(images.contains(german ? "Dokument" : "Document"), "\(images)")
        XCTAssertEqual(choices, german
                       ? ["Ersetzen · Rechts (Ziel)", "Überspringen", "Ersetzen · Links (Ziel)"]
                       : ["Replace · Right (Destination)", "Skip", "Replace · Left (Destination)"])
    }

    @MainActor
    func test_SyncSheet_TwoWaySummaryWrapsAtMinimumWidthWithoutShrinkingButtons() async throws {
        for index in 1...2 {
            try write("left-\(index)", "123456", in: src)
            try write("right-\(index)", "1234567", in: dst)
            try write("conflict-\(index)", "old", in: src)
            try write("conflict-\(index)", "longer", in: dst)
            // Include the skipped-folder count so even the English summary needs to wrap with compact buttons.
            try write("shared-\(index)/ignored.txt", "left", in: src)
            try write("shared-\(index)/ignored.txt", "right", in: dst)
        }
        try write("same", "OK", in: src)
        try FileManager.default.copyItem(at: src.appendingPathComponent("same"), to: dst.appendingPathComponent("same"))
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.includeSubdirectories = false
        session.startScan()
        for _ in 0..<300 where session.phase != .plan { try await Task.sleep(for: .milliseconds(10)) }
        session.setSyncToLeft(true)
        for _ in 0..<300 where session.phase != .plan { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.identicalCount, 1)
        XCTAssertEqual(session.skippedDirectoryCount, 2)
        XCTAssertEqual(session.conflictEntries.count, 2)
        XCTAssertEqual(session.selectedByteCount, 26)
        let sheet = SyncSheetView(session: session, onClose: {})
        func measure(_ width: CGFloat, size: ControlSize) -> (height: CGFloat, buttons: [NSSize]) {
            var buttons: [NSSize] = []
            let probe = FooterButtonProbe { buttons.append($0) }
            let host = NSHostingView(rootView: sheet.footer.controlSize(size).buttonStyle(probe).frame(width: width))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            print("Sync footer", size, width, "height", host.frame.height, "buttons", buttons)
            return (host.frame.height, buttons.sorted { $0.width < $1.width })
        }
        for size in [ControlSize.regular, .small] {
            let narrow = measure(640, size: size)
            let wide = measure(1_100, size: size)
            XCTAssertGreaterThan(narrow.height, wide.height, "Summary did not wrap with \(size) controls")
            XCTAssertEqual(wide.buttons.count, 4)
            XCTAssertEqual(narrow.buttons, wide.buttons, "Button sizes changed with \(size) controls")
        }
    }

    @MainActor
    func test_TwoWayConflict_SwitchingDirectionUpdatesByteCountAndIsDirectory() async throws {
        try write("item", "small", in: src)                               // 5 bytes, file
        try write("item/big.bin", String(repeating: "x", count: 500), in: dst)  // 500 bytes, directory
        let session = SyncSession(leftURL: src, rightURL: dst, direction: .leftToRight)
        session.startScan()
        for _ in 0..<300 {
            if case .plan = session.phase { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .plan = session.phase else { return XCTFail("initial scan did not reach plan") }
        session.setSyncToLeft(true)
        for _ in 0..<300 {
            if case .plan = session.phase, session.isBidirectional { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .plan = session.phase else { return XCTFail("two-way scan did not reach plan") }
        let entry = try XCTUnwrap(session.entries.first { $0.relativePath == "item" })
        XCTAssertEqual(entry.action, .conflict)
        session.setConflictChoice(id: entry.id, .rightToLeft)
        let updated = try XCTUnwrap(session.entries.first { $0.relativePath == "item" })
        XCTAssertTrue(updated.isDirectory)
        XCTAssertEqual(updated.byteCount, 500)
        session.setConflictChoice(id: entry.id, .leftToRight)
        let back = try XCTUnwrap(session.entries.first { $0.relativePath == "item" })
        XCTAssertFalse(back.isDirectory)
        XCTAssertEqual(back.byteCount, 5)
    }

    func test_RemoveOwnArtifacts_RemovesReadOnlyLeftoverDirectory() throws {
        let copyDir = dst.appendingPathComponent("folder-copy", isDirectory: true)
        let artifact = copyDir.appendingPathComponent(".sync-backup-1A2B3C4D-old", isDirectory: true)
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: artifact.appendingPathComponent("inner.txt"))
        XCTAssertEqual(chmod(artifact.path, 0o555), 0)
        try DirectorySynchronizer.removeOwnArtifacts(inCopy: copyDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
    }
}

/// Observe the platform's actual button frames without relying on AppKit's private view hierarchy.
private struct FooterButtonProbe: PrimitiveButtonStyle {
    let record: (CGSize) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.automatic)
            .background(GeometryReader { proxy in
                record(proxy.size)
                return Color.clear
            })
    }
}

/// What the injected Trash received, in order.
private final class TrashLog {
    var names: [String] = []
}
