import XCTest
@testable import SudoCommander

/// Deterministically replace a pending source at an actual suspension point.
final class TransferSourceTests: XCTestCase {
    private struct Fixture: Sendable {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var folder: URL { root.appendingPathComponent("From") }
        var target: URL { root.appendingPathComponent("To") }
        var first: URL { folder.appendingPathComponent("A.txt") }
        var second: URL { folder.appendingPathComponent("B.txt") }
        var saved: URL { root.appendingPathComponent("Saved.txt") }
        var result: URL { target.appendingPathComponent("B.txt") }

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data("A".utf8).write(to: first)
            try Data("B".utf8).write(to: second)
        }

        func replace() {
            do {
                try FileManager.default.moveItem(at: second, to: saved)
                try Data("X".utf8).write(to: second, options: .withoutOverwriting)
            } catch {
                XCTFail(error.localizedDescription)
            }
        }

        func items() async throws -> [FileItem] {
            let entries = try await DirectoryLister().list(url: folder, showHidden: true)
            let files = entries.filter { !$0.isParentEntry }.sorted { $0.name < $1.name }
            XCTAssertEqual(files.map(\.name), ["A.txt", "B.txt"])
            XCTAssertTrue(files.allSatisfy { $0.listedInode != nil })
            return files
        }

        func checkReplacement() throws {
            XCTAssertEqual(try Data(contentsOf: saved), Data("B".utf8))
            XCTAssertEqual(try Data(contentsOf: second), Data("X".utf8))
        }
    }

    private func checkBatch(move: Bool, listed: Bool, beforeStart: Bool = false) async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let items = try await files.items()
        let service = FileOperationService()
        let progress: FileOperationService.ProgressCallback = { step in
            if !beforeStart, step.currentItem == 2, step.bytesDone <= 1 {
                files.replace()
            }
        }
        if beforeStart { files.replace() }
        do {
            switch (move, listed) {
            case (true, true): try await service.move(items: items, to: files.target, progress: progress)
            case (false, true): try await service.copy(items: items, to: files.target, progress: progress)
            case (true, false): try await service.move(urls: items.map(\.url), to: files.target, progress: progress)
            case (false, false): try await service.copy(urls: items.map(\.url), to: files.target, progress: progress)
            }
            XCTFail("The replacement was counted as a successful transfer")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 1)
            XCTAssertEqual(error.failures.count, 1)
            XCTAssertTrue(error.failures.first?.contains("B.txt") == true)
        }
        try files.checkReplacement()
        XCTAssertTrue(POSIXFileSystem.isConfirmedAbsent(files.result))
        XCTAssertEqual(try Data(contentsOf: files.target.appendingPathComponent("A.txt")), Data("A".utf8))
        XCTAssertEqual(FileManager.default.fileExists(atPath: files.first.path), !move)
    }

    func test_CopyKeptSelectionThroughProgress() async throws { try await checkBatch(move: false, listed: true) }
    func test_MoveKeptSelectionThroughProgress() async throws { try await checkBatch(move: true, listed: true) }
    func test_CopyRejectsReplacementBeforeStart() async throws { try await checkBatch(move: false, listed: true, beforeStart: true) }
    func test_MoveRejectsReplacementBeforeStart() async throws { try await checkBatch(move: true, listed: true, beforeStart: true) }
    func test_PastedCopyCapturesAllSourcesBeforeProgress() async throws { try await checkBatch(move: false, listed: false) }
    func test_DroppedMoveCapturesAllSourcesBeforeProgress() async throws { try await checkBatch(move: true, listed: false) }

    private func checkConflict(move: Bool, exact: Bool) async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let items = try await files.items()
        let second = try XCTUnwrap(items.last)
        try Data("keep".utf8).write(to: files.result)
        let service = FileOperationService()
        let decide: FileOperationService.ConflictResolver = { _, _ in
            files.replace()
            return FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }
        do {
            switch (move, exact) {
            case (true, true): try await service.move(item: second, toExactDestination: files.result, conflictResolver: decide)
            case (false, true): try await service.copy(item: second, toExactDestination: files.result, conflictResolver: decide)
            case (true, false): try await service.move(items: [second], to: files.target, conflictResolver: decide)
            case (false, false): try await service.copy(items: [second], to: files.target, conflictResolver: decide)
            }
            XCTFail("A replacement must not overwrite an existing destination")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertEqual(batch.failures.count, 1)
        } catch let error as FileOperationError {
            XCTAssertTrue(move && exact)
            XCTAssertEqual(error.message, String(localized: "The source has changed. Check the original and select it again."))
        }
        try files.checkReplacement()
        XCTAssertEqual(try Data(contentsOf: files.result), Data("keep".utf8))
    }

    func test_CopyRechecksAfterApproval() async throws { try await checkConflict(move: false, exact: false) }
    func test_MoveRechecksAfterApproval() async throws { try await checkConflict(move: true, exact: false) }
    func test_ExactCopyRechecksAfterApproval() async throws { try await checkConflict(move: false, exact: true) }
    func test_ExactMoveRechecksAfterApproval() async throws { try await checkConflict(move: true, exact: true) }

    func test_CrossVolumeMoveNeverRemovesAReplacementAfterPublishing() async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let service = FileOperationService(volumeComparison: { _, _ in false }, renameEntry: { temp, parent, name, replacing in
            try POSIXFileSystem.rename(temp, toParent: parent, name: name, replacing: replacing)
            if name == "B.txt" { files.replace() }
        })
        do {
            try await service.move(urls: [files.second], to: files.target)
            XCTFail("Removing a replacement after staging must fail")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertTrue(batch.localizedDescription.contains(files.result.path))
        }
        try files.checkReplacement()
        XCTAssertEqual(try Data(contentsOf: files.result), Data("B".utf8))
    }

    private func checkMerge(move: Bool) async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let manager = FileManager.default
        let existing = files.target.appendingPathComponent("From")
        let child = existing.appendingPathComponent("B.txt")
        try manager.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: child)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 120)], ofItemAtPath: child.path)
        let decision: FileOperationService.ConflictResolver = { source, _ in
            if source.lastPathComponent == "B.txt" { files.replace() }
            return FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }
        let service = FileOperationService()
        do {
            if move {
                try await service.move(urls: [files.folder], to: files.target, conflictResolver: decision)
            } else {
                try await service.copy(urls: [files.folder], to: files.target, conflictResolver: decision)
            }
            XCTFail("The source changed while the merge was waiting")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertTrue(batch.localizedDescription.contains("B.txt"))
        }
        try files.checkReplacement()
        XCTAssertEqual(try Data(contentsOf: child), Data("keep".utf8))
    }

    func test_CopyMergeRechecksAfterNewerFileDecision() async throws { try await checkMerge(move: false) }
    func test_MoveMergeRechecksAfterNewerFileDecision() async throws { try await checkMerge(move: true) }

    func test_CopyRejectsReplacementDuringStaging() async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let service = FileOperationService()
        service.allowCloneFastPath = false
        do {
            try await service.copy(urls: [files.second], to: files.target, progress: { step in
                if step.bytesDone == 1 { files.replace() }
            })
            XCTFail("The source changed during the copy")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
        }
        try files.checkReplacement()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.target.path), [])
    }

    func test_CrossVolumeMoveNeverRemovesReplacedChildrenAfterPublishing() async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let service = FileOperationService(volumeComparison: { _, _ in false }, renameEntry: { temp, parent, name, replacing in
            try POSIXFileSystem.rename(temp, toParent: parent, name: name, replacing: replacing)
            if name == "From" { files.replace() }
        })
        do {
            try await service.move(urls: [files.folder], to: files.target)
            XCTFail("The source tree changed after publication")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
            XCTAssertTrue(batch.localizedDescription.contains(files.target.path))
        }
        try files.checkReplacement()
        XCTAssertEqual(try Data(contentsOf: files.first), Data("A".utf8))
        XCTAssertEqual(try Data(contentsOf: files.target.appendingPathComponent("From/B.txt")), Data("B".utf8))
    }

    func test_FastFolderMoveRechecksApprovalOfDescendants() async throws {
        let files = try Fixture()
        defer { try? FileManager.default.removeItem(at: files.root) }
        let entries = try await DirectoryLister().list(url: files.root, showHidden: true)
        let item = try XCTUnwrap(entries.first { $0.name == "From" })
        let original = try await files.items()
        let inode = try XCTUnwrap(original.last?.listedInode)
        let service = FileOperationService()
        let approval: TransferSource.Approval = { url, info in
            url.lastPathComponent != "B.txt" || info.st_ino == inode
        }
        do {
            try await service.move(items: [item], to: files.target, approval: approval, progress: { _ in files.replace() })
            XCTFail("Moving the entire folder bypassed approval of its contents")
        } catch let batch as FileOperationBatchError {
            XCTAssertEqual(batch.succeededCount, 0)
        }
        try files.checkReplacement()
        XCTAssertTrue(POSIXFileSystem.isConfirmedAbsent(files.target.appendingPathComponent("From")))
    }
}
