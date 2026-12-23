import XCTest
@testable import SudoCommander

final class CopilotPlanEngineTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("SCPlan-" + UUID().uuidString, isDirectory: true)
    private var left: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var right: URL { root.appendingPathComponent("Other", isDirectory: true) }

    override func setUpWithError() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        try files.createDirectory(at: left, withIntermediateDirectories: false)
        try files.createDirectory(at: right, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    private func scan(both: Bool = true, recursive: Bool = false) async throws -> CopilotInventory {
        try await CopilotInventoryScanner.scan(.init(source: left, destination: both ? right : nil,
                                                    scope: both ? .both : .active, recursive: recursive, selection: []))
    }

    @discardableResult
    private func put(_ path: String, in folder: URL? = nil, text: String? = nil) throws -> URL {
        let url = (folder ?? left).appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text ?? path).utf8).write(to: url)
        return url
    }

    private func step(_ kind: CopilotPlanKind, _ ids: [Int] = [], other: Bool = false,
                      folder: String = "", name: String = "") -> CopilotPlanStep {
        .init(kind: kind, ids: ids, isTarget: other, folder: folder, name: name)
    }

    private func reject(_ steps: [CopilotPlanStep], in inventory: CopilotInventory, line: UInt = #line) async {
        do {
            _ = try await CopilotPlanEngine.prepare(steps, in: inventory)
            XCTFail("Unsafe plan was accepted: \(steps)", line: line)
        } catch { XCTAssertFalse(error is CancellationError, line: line) }
    }

    func test_Organize_OnlyTopLevelSourceFilesAndNoWriteDuringPreview() async throws {
        for path in ["a.pdf", "b.PDF", "Äpfel.jpg", "Readme", "Sub/nested.txt", ".hidden", "password.txt"] {
            try put(path)
        }
        try put("other.txt", in: right)
        let inventory = try await scan(recursive: true)
        let plan = try await CopilotPlanEngine.organize(inventory)
        XCTAssertEqual(plan.steps.count, 6)
        XCTAssertEqual(plan.changes.map(\.id), Array(1...7))
        let names = plan.changes.compactMap(\.source).map(\.lastPathComponent).sorted()
        XCTAssertEqual(names, ["a.pdf", "b.PDF", "Äpfel.jpg", "Readme"].sorted())
        XCTAssertTrue(plan.changes.allSatisfy { !files.fileExists(atPath: $0.target.path) })
        let report = await CopilotPlanEngine.run(plan) { _ in }
        XCTAssertEqual(report.completed, plan.changes, report.message)
        XCTAssertTrue(report.uncertain.isEmpty && report.pending.isEmpty)
        for path in ["PDF/a.pdf", "PDF/b.PDF", "JPG/Äpfel.jpg", "Sub/nested.txt", ".hidden", "password.txt"] {
            XCTAssertTrue(files.fileExists(atPath: left.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: right.path), ["other.txt"])
        let replay = await CopilotPlanEngine.run(plan) { _ in XCTFail("Plan was replayed") }
        XCTAssertEqual(replay.pending, plan.changes)
    }

    func test_PrepareAndRun_BothDirectionsNestedRenameAndMultiChunkCopy() async throws {
        let original = try put("a.txt", text: String(repeating: "A", count: 1_048_579))
        let empty = try put("b.txt", text: "")
        let nested = try put("Projects/sample.tar.gz", in: right)
        let moved = try put("invoice.pdf", in: right)
        let inventory = try await scan(recursive: true)
        func id(_ url: URL) throws -> Int { try XCTUnwrap(inventory.entries.first { $0.url.path == url.path }?.id) }
        let steps = [
            step(.createFolder, other: true, name: "Copies"),
            step(.copy, [try id(original), try id(empty)], other: true, folder: "Copies"),
            step(.rename, [try id(nested)], name: "updated.tar.gz"),
            step(.move, [try id(moved)])
        ]
        let plan = try await CopilotPlanEngine.prepare(steps, in: inventory)
        let targets = ["Copies", "Copies/a.txt", "Copies/b.txt", "Projects/updated.tar.gz"].map { right.appendingPathComponent($0) }
            + [left.appendingPathComponent("invoice.pdf")]
        XCTAssertEqual(plan.changes.map(\.target.path), targets.map(\.path))
        let report = await CopilotPlanEngine.run(plan) { _ in }
        XCTAssertEqual(report.completed, plan.changes, report.message)
        XCTAssertEqual(try Data(contentsOf: targets[1]), try Data(contentsOf: original))
        XCTAssertEqual(try Data(contentsOf: targets[2]), try Data(contentsOf: empty))
        XCTAssertEqual(try Data(contentsOf: targets[3]), Data("Projects/sample.tar.gz".utf8))
        XCTAssertEqual(try Data(contentsOf: targets[4]), Data("invoice.pdf".utf8))
        XCTAssertFalse(files.fileExists(atPath: nested.path))
        XCTAssertFalse(files.fileExists(atPath: moved.path))
    }

    func test_Plan_RejectsInvalidIDsArgumentsUnsafeNamesAliasesAndUnavailableSides() async throws {
        let original = try put("a.txt")
        try files.linkItem(at: original, to: left.appendingPathComponent("second.txt"))
        try put("Sub/nested.txt")
        let inventory = try await scan(both: false)
        let first = try XCTUnwrap(inventory.entries.first { $0.relativePath == "a.txt" }?.id)
        let folder = try XCTUnwrap(inventory.entries.first { $0.isDirectory }?.id)
        let alias = try XCTUnwrap(inventory.entries.first { $0.relativePath == "second.txt" }?.id)
        let create = step(.createFolder, name: "New")
        let invalid = [
            step(.copy), step(.move, [0]), step(.move, [-1]), step(.move, [999]), step(.move, [folder]),
            step(.createFolder, [first], name: "Folder"), step(.createFolder, other: true, name: "Opposite"),
            step(.createFolder, name: "A/B"), step(.createFolder, name: ".."), step(.createFolder, name: "secret"),
            step(.createFolder, name: "x\u{202e}txt"), step(.createFolder, name: ".private"), step(.createFolder, name: "Sub"),
            step(.rename, [first], name: "a.pdf"), step(.rename, [first], name: "a.txt"), step(.rename, [first], name: "../a.txt"),
            step(.rename, [first], other: true, name: "a1.txt"), step(.rename, [first, alias], name: "one.txt"),
            step(.copy, [first]), step(.copy, [first], other: true), step(.move, [first], folder: "Sub"),
            step(.copy, [first], folder: "New", name: "pick.txt"), step(.copy, [first, alias], folder: "New"),
            step(.move, [first, first], folder: "New")
        ]
        for action in invalid { await reject([create, action], in: inventory) }
        await reject([step(.copy, [first], folder: "New"), create], in: inventory)
        await reject([create, step(.copy, [first], folder: "New"), step(.rename, [first], name: "b.txt")], in: inventory)
        XCTAssertFalse(files.fileExists(atPath: left.appendingPathComponent("New").path))
    }

    func test_Plan_RejectsPackageFoldersBeforeApprovalOrAnyWrite() async throws {
        let original = try put("notes.txt")
        let inventory = try await scan()
        let id = try XCTUnwrap(inventory.entries.first?.id)
        for name in ["Archive.app", "Demo.xcodeproj", "Tools.APP", "Document.rtfd"] {
            await reject([step(.createFolder, name: name)], in: inventory)
            await reject([step(.createFolder, other: true, name: name),
                          step(.move, [id], other: true, folder: name)], in: inventory)
        }
        let ordinary = try await CopilotPlanEngine.prepare(
            [step(.createFolder, name: "Archive.2026"), step(.move, [id], folder: "Archive.2026")], in: inventory)
        XCTAssertEqual(ordinary.changes.count, 2)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: left.path), [original.lastPathComponent])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: right.path), [])
    }

    func test_Plan_RejectsConflictingTargetsAndOverlappingRoots() async throws {
        try put("A/x.txt")
        try put("B/x.txt")
        try files.createSymbolicLink(at: right.appendingPathComponent("Taken"), withDestinationURL: root.appendingPathComponent("gone"))
        let inventory = try await scan(recursive: true)
        let ids = inventory.entries.filter { !$0.isDirectory }.map(\.id)
        XCTAssertEqual(ids.count, 2)
        await reject([step(.copy, ids, other: true)], in: inventory)
        await reject([step(.createFolder, other: true, name: "Taken")], in: inventory)
        let nested = try await CopilotInventoryScanner.scan(.init(source: left, destination: left.appendingPathComponent("A"),
                                                                scope: .both, recursive: false, selection: []))
        await reject([step(.createFolder, other: true, name: "Other")], in: nested)
    }

    func test_Plan_EnforcesStepAndChangeLimitsIncludingFolderCreation() async throws {
        for index in 1...13 { try put("test.t\(index)") }
        let inventory = try await scan(both: false)
        do {
            _ = try await CopilotPlanEngine.organize(inventory)
            XCTFail("More than 12 types must not be silently truncated")
        } catch { XCTAssertFalse(error is CancellationError) }
        let steps = (1...24).map { step(.createFolder, name: "Type\($0)") }
        let plan = try await CopilotPlanEngine.prepare(steps, in: inventory)
        XCTAssertEqual(plan.changes.count, 24)
        await reject([], in: inventory)
        await reject(steps + [step(.createFolder, name: "Next")], in: inventory)
        await reject([step(.createFolder, name: "New"), step(.copy, Array(1...250), folder: "New")], in: inventory)
    }

    func test_Run_RejectsEditedPreviewAndSourceReplacementBeforeFirstWrite() async throws {
        let original = try put("a.txt")
        let inventory = try await scan()
        let steps = [step(.createFolder, name: "New"), step(.copy, [1], folder: "New")]
        let plan = try await CopilotPlanEngine.prepare(steps, in: inventory)
        let replacement = CopilotChange(id: 1, kind: .createFolder, source: nil, target: root.appendingPathComponent("outside"))
        let forged = CopilotChangePlan(inventory: inventory, steps: steps, changes: [replacement, plan.changes[1]])
        let edited = await CopilotPlanEngine.run(forged) { _ in XCTFail("Edited preview") }
        XCTAssertEqual(edited.pending, forged.changes)
        XCTAssertFalse(files.fileExists(atPath: replacement.target.path))
        try Data("other".utf8).write(to: original, options: .atomic)
        let report = await CopilotPlanEngine.run(plan) { _ in XCTFail("Stale source") }
        XCTAssertEqual(report.pending, plan.changes)
        XCTAssertFalse(files.fileExists(atPath: plan.changes[0].target.path))
    }

    func test_Run_RechecksInPlaceWriteBetweenTwoSteps() async throws {
        let original = try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.createFolder, name: "New"), step(.move, [1], folder: "New")],
                                                       in: scan())
        let report = await CopilotPlanEngine.run(plan) { count in
            if count == 1 { try? Data("modified".utf8).write(to: original) }
        }
        XCTAssertEqual(report.completed, [plan.changes[0]])
        XCTAssertEqual(report.pending, [plan.changes[1]])
        XCTAssertTrue(report.uncertain.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("modified".utf8))
        XCTAssertFalse(files.fileExists(atPath: plan.changes[1].target.path))
    }

    func test_Run_LateTargetCreationPreservesForeignFileAndCleansOwnedStage() async throws {
        let original = try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.copy, [1], other: true)], in: scan())
        let report = await CopilotPlanEngine.run(plan, beforePublish: { _, target in
            try Data("foreign".utf8).write(to: target)
        }, progress: { _ in XCTFail("Race must not overwrite") })
        XCTAssertEqual(report.pending, plan.changes)
        XCTAssertTrue(report.uncertain.isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: right.path), ["a.txt"])
        XCTAssertEqual(try Data(contentsOf: plan.changes[0].target), Data("foreign".utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("a.txt".utf8))
    }

    func test_Run_StageSubstitutionNeverPublishesOrRemovesForeignEntry() async throws {
        try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.copy, [1], other: true)], in: scan())
        let saved = root.appendingPathComponent("Saved")
        let report = await CopilotPlanEngine.run(plan, beforePublish: { temp, _ in
            try FileManager.default.moveItem(at: temp, to: saved)
            try Data("foreign".utf8).write(to: temp)
        }, progress: { _ in XCTFail("Substituted stage") })
        XCTAssertEqual(report.uncertain, plan.changes)
        XCTAssertTrue(report.pending.isEmpty)
        let names = try files.contentsOfDirectory(atPath: right.path)
        XCTAssertEqual(names.count, 1)
        let name = try XCTUnwrap(names.first)
        XCTAssertTrue(name.hasPrefix(".sudocommander-plan-"))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent(name)), Data("foreign".utf8))
        XCTAssertEqual(try Data(contentsOf: saved), Data("a.txt".utf8))
    }

    func test_Run_SwappedParentNeverRedirectsPublicationOrCleanup() async throws {
        try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.copy, [1], other: true)], in: scan())
        let saved = root.appendingPathComponent("Saved")
        let foreign = root.appendingPathComponent("Foreign", isDirectory: true)
        try files.createDirectory(at: foreign, withIntermediateDirectories: false)
        let report = await CopilotPlanEngine.run(plan, beforePublish: { temp, _ in
            let folder = temp.deletingLastPathComponent()
            try FileManager.default.moveItem(at: folder, to: saved)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: foreign)
            try Data("foreign".utf8).write(to: foreign.appendingPathComponent(temp.lastPathComponent))
        }, progress: { _ in XCTFail("Replaced parent") })
        XCTAssertEqual(report.pending, plan.changes)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: saved.path).isEmpty)
        let remaining = try files.contentsOfDirectory(at: foreign, includingPropertiesForKeys: nil)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(remaining.first)), Data("foreign".utf8))
        XCTAssertFalse(files.fileExists(atPath: plan.changes[0].target.path))
    }

    func test_Run_NewLinkInAncestryBlocksPublicationEvenWhenParentIdentityIsUnchanged() async throws {
        try put("a.txt")
        let nested = right.appendingPathComponent("Destination", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        let inventory = try await CopilotInventoryScanner.scan(.init(source: left, destination: nested, scope: .both,
                                                                    recursive: false, selection: []))
        let plan = try await CopilotPlanEngine.prepare([step(.copy, [1], other: true)], in: inventory)
        let saved = root.appendingPathComponent("Saved", isDirectory: true)
        let previous = right
        let report = await CopilotPlanEngine.run(plan, beforePublish: { _, _ in
            try FileManager.default.moveItem(at: previous, to: saved)
            try FileManager.default.createSymbolicLink(at: previous, withDestinationURL: saved)
        }, progress: { _ in XCTFail("New link in ancestry") })
        XCTAssertEqual(report.pending, plan.changes)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: nested.path).isEmpty)
    }

    func test_Run_LostResultIsUncertainAndRemainingChangesArePending() async throws {
        try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.createFolder, name: "New"), step(.move, [1], folder: "New")],
                                                       in: scan())
        let folder = plan.changes[0].target
        let saved = root.appendingPathComponent("Saved", isDirectory: true)
        let report = await CopilotPlanEngine.run(plan) { count in
            if count == 1 {
                try? FileManager.default.moveItem(at: folder, to: saved)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
        }
        XCTAssertTrue(report.completed.isEmpty)
        XCTAssertEqual(report.uncertain, [plan.changes[0]])
        XCTAssertEqual(report.pending, [plan.changes[1]])
        XCTAssertTrue(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func test_Run_CancelLeavesCompletedChangeAndRemovesPendingTemporaryCopy() async throws {
        try put("a.txt")
        let plan = try await CopilotPlanEngine.prepare([step(.createFolder, name: "New"), step(.copy, [1], folder: "New")],
                                                       in: scan())
        let report = await Task {
            await CopilotPlanEngine.run(plan, beforePublish: { _, target in
                if target.lastPathComponent == "a.txt" { withUnsafeCurrentTask { $0?.cancel() } }
            }, progress: { _ in })
        }.value
        XCTAssertEqual(report.completed, [plan.changes[0]])
        XCTAssertEqual(report.pending, [plan.changes[1]])
        XCTAssertTrue(report.uncertain.isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: plan.changes[0].target.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: left.appendingPathComponent("a.txt")), Data("a.txt".utf8))
    }
}
