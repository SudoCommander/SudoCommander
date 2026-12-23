import Darwin
import XCTest
@testable import SudoCommander

/// Moves and exact-destination copies must never lose data: not when removing the
/// source fails halfway, not when an entry changes during the operation, and not
/// when the destination overlaps the source. `volumeComparison` returning false
/// forces the cross-volume path (copy, then remove the source); true forces the
/// same-volume rename path.
final class MoveSafetyTests: XCTestCase {
    private var base: URL!
    private var source: URL!
    private var destination: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("move-safety-\(UUID().uuidString)")
        source = base.appendingPathComponent("source/tree")
        destination = base.appendingPathComponent("destination/tree")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: source.appendingPathComponent("first.txt"))
        try Data("second".utf8).write(to: source.appendingPathComponent("second.txt"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: base)
    }

    func test_VolumeComparisonFollowsDestinationDirectoryLinkButNotSourceEntryLink() async throws {
        let fm = FileManager.default
        let mount = try TestDiskVolume.mount(format: "APFS", for: self)
        let folder = mount.appendingPathComponent("target", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let link = base.appendingPathComponent("on-second-volume")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let marker = folder.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: marker)
        let sourceLink = base.appendingPathComponent("link-entry")
        try fm.createSymbolicLink(at: sourceLink, withDestinationURL: marker)
        let target = link.appendingPathComponent("first.txt")
        let original = source.appendingPathComponent("first.txt")
        let service = FileOperationService()
        XCTAssertFalse(service.isSameVolume(src: original, dst: target))
        XCTAssertTrue(service.isSameVolume(src: marker, dst: target))
        XCTAssertFalse(service.isSameVolume(src: sourceLink, dst: target))
        let moved = try await service.move(urls: [original], to: link)
        XCTAssertEqual(moved, 1)
        XCTAssertFalse(fm.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
    }

    func test_TopLevelFIFOCopySkipsBeforeConflictAndKeepsDestination() async throws {
        let pipe = source.appendingPathComponent("events")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let dir = destination.deletingLastPathComponent()
        let existing = dir.appendingPathComponent("events")
        try Data("keep".utf8).write(to: existing)
        let service = FileOperationService()
        let copied = try await service.copy(urls: [pipe, source.appendingPathComponent("first.txt")], to: dir, conflictResolver: { _, _ in
            XCTFail("A special file cannot be copied and must not ask about overwriting its namesake")
            return FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        })
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(service.skippedSpecialFiles, ["events"])
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("first.txt")), Data("first".utf8))
    }

    func test_GeneratedAlternativesFitEvenWhenTheExtensionConsumesTheWholeName() throws {
        let parent = destination.deletingLastPathComponent()
        let name = "a." + String(repeating: "x", count: 253)
        let original = parent.appendingPathComponent(name)
        let originalData = Data("original".utf8)
        try originalData.write(to: original, options: .withoutOverwriting)
        let service = FileOperationService()
        let second = try service.nonConflictingURL(for: original)
        let archiveCandidate = try AppViewModel.freeLocalURL(dir: parent, name: name)
        XCTAssertEqual(archiveCandidate.lastPathComponent, second.lastPathComponent)
        for url in [second, try service.nonConflictingDuplicateURL(for: original)] {
            XCTAssertLessThanOrEqual(url.lastPathComponent.utf8.count, 255)
            try Data("alternative".utf8).write(to: url, options: .withoutOverwriting)
        }
        let third = try service.nonConflictingURL(for: original)
        XCTAssertNotEqual(third.lastPathComponent, second.lastPathComponent)
        XCTAssertTrue(third.lastPathComponent.contains(" 3"))
        XCTAssertTrue(third.lastPathComponent.hasPrefix("a"))
        try Data("third".utf8).write(to: third, options: .withoutOverwriting)
        XCTAssertEqual(try Data(contentsOf: original), originalData)
    }

    func test_GeneratedNamesFitInDecomposedSpellingAndPreserveCompoundArchiveExtension() throws {
        let parent = destination.deletingLastPathComponent()
        let stem = String(repeating: "é", count: 81)
        let original = parent.appendingPathComponent(stem + ".tar.gz")
        try Data("keep".utf8).write(to: original, options: .withoutOverwriting)
        let copy = try FileOperationService().nonConflictingDuplicateURL(for: original)
        XCTAssertLessThanOrEqual(copy.lastPathComponent.decomposedStringWithCanonicalMapping.utf8.count, 255)
        XCTAssertTrue(copy.lastPathComponent.hasSuffix(".tar.gz"))
        try Data("copy".utf8).write(to: copy, options: .withoutOverwriting)
        let link = try LinkService.create(.symbolicLink, to: original, in: parent)
        XCTAssertTrue(link.lastPathComponent.hasSuffix(" 2.tar.gz"))
        XCTAssertEqual(try Data(contentsOf: link), Data("keep".utf8))
    }

    func test_UnrepresentableInitialNameIsNotMistakenForAFreeArchiveOrLinkName() throws {
        let parent = destination.deletingLastPathComponent()
        let long = String(repeating: "z", count: 300) + ".zip"
        let candidate = try AppViewModel.freeLocalURL(dir: parent, name: long)
        XCTAssertLessThanOrEqual(candidate.lastPathComponent.utf8.count, 255)
        XCTAssertTrue(candidate.lastPathComponent.hasSuffix(".zip"))
        try Data("first".utf8).write(to: candidate, options: .withoutOverwriting)
        let next = try AppViewModel.freeLocalURL(dir: parent, name: long)
        XCTAssertNotEqual(candidate.lastPathComponent, next.lastPathComponent)
        try Data("next".utf8).write(to: next, options: .withoutOverwriting)
        XCTAssertEqual(try Data(contentsOf: candidate), Data("first".utf8))
    }

    func test_Move_PartialSourceRemoval_KeepsCompleteDestination() async throws {
        let manager = PartialRemovalFileManager(source: source)
        let service = FileOperationService(fileManager: manager, volumeComparison: { _, _ in false })

        do {
            try await service.move(urls: [source], to: destination.deletingLastPathComponent())
            XCTFail("Partial source cleanup must be reported")
        } catch let error as FileOperationBatchError {
            XCTAssertEqual(error.succeededCount, 0)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("first.txt").path))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("second.txt")), Data("second".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("second.txt")), Data("second".utf8))
    }

    func test_Move_PartialSourceRemovalOnOverwrite_KeepsNewAndOldDestination() async throws {
        try Data("old destination".utf8).write(to: destination)
        let manager = PartialRemovalFileManager(source: source)
        let service = FileOperationService(fileManager: manager, volumeComparison: { _, _ in false })
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            try await service.move(urls: [source], to: destination.deletingLastPathComponent(), conflictResolver: resolver)
            XCTFail("Partial source cleanup must be reported")
        } catch is FileOperationBatchError {
            // Expected: the completed destination and its old version must both survive.
        }

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("second.txt")), Data("second".utf8))
        let backups = try FileManager.default.contentsOfDirectory(
            at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix(".sudocommander-inprogress-") }
        XCTAssertEqual(backups.count, 1)
        if let backup = backups.first {
            XCTAssertEqual(try Data(contentsOf: backup), Data("old destination".utf8))
        }
    }

    func test_Move_AcrossVolumesWithFIFO_LeavesEntireSourceAndExistingTargetUntouched() async throws {
        let fifo = source.appendingPathComponent("events.pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        try Data("old destination".utf8).write(to: destination)
        let service = FileOperationService(volumeComparison: { _, _ in false })
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            try await service.move(urls: [source], to: destination.deletingLastPathComponent(), conflictResolver: resolver)
            XCTFail("A move must not discard a source entry that was not copied")
        } catch is FileOperationBatchError {
            // Expected: copy mode may skip IPC entries, move mode must retain them.
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: fifo.path))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("old destination".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["tree"])
    }

    func test_Move_AcrossVolumesSuccessful_RemovesSourceAndKeepsAllFiles() async throws {
        let service = FileOperationService(volumeComparison: { _, _ in false })
        let count = try await service.move(urls: [source], to: destination.deletingLastPathComponent())

        XCTAssertEqual(count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("second.txt")), Data("second".utf8))
    }

    func test_Copy_IntoSourceAncestor_RejectsMergeWithoutChangingSource() async throws {
        let nested = source.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("inner".utf8).write(to: nested.appendingPathComponent("first.txt"))
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            try await FileOperationService().copy(
                url: source, toExactDestination: source.deletingLastPathComponent(), conflictResolver: resolver)
            XCTFail("An overlapping merge must be rejected")
        } catch is FileOperationBatchError {
            // Expected.
        }

        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("first.txt")), Data("inner".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path), ["tree"])
    }

    func test_Move_IntoSourceAncestor_RejectsMergeWithoutChangingSource() async throws {
        let nested = source.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("inner".utf8).write(to: nested.appendingPathComponent("first.txt"))
        let item = FileItem(id: source.path, url: source, name: "tree", displayName: "tree",
                            kind: .directory, size: nil, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            try await FileOperationService().move(
                item: item, toExactDestination: source.deletingLastPathComponent(), conflictResolver: resolver)
            XCTFail("An overlapping merge must be rejected")
        } catch is FileOperationError {
            // Expected.
        }

        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("first.txt")), Data("inner".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path), ["tree"])
    }

    func test_CopyToExactDestination_InsideItselfViaSymlink_IsRejected() async throws {
        let link = base.appendingPathComponent("source-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let nonExistentTarget = link.appendingPathComponent("tree-copy")
        let item = FileItem(id: source.path, url: source, name: "tree", displayName: "tree",
                            kind: .directory, size: nil, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let expected = String(localized: "A folder cannot be copied into itself")

        for call: () async throws -> Int in [
            { try await FileOperationService().copy(url: self.source, toExactDestination: nonExistentTarget) },
            { try await FileOperationService().copy(item: item, toExactDestination: nonExistentTarget) }
        ] {
            do {
                _ = try await call()
                XCTFail("copying into a non-existent path beneath a symlink to the source must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
            }
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), ["first.txt", "second.txt"])
    }

    func test_CopyToExactDestination_InsideItselfViaCaseMismatch_IsRejected() async throws {
        let upper = base.appendingPathComponent("source/TREE")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: upper.path), "Volume is case-sensitive")
        let nonExistentTarget = upper.appendingPathComponent("tree-copy")
        let expected = String(localized: "A folder cannot be copied into itself")

        do {
            _ = try await FileOperationService().copy(url: source, toExactDestination: nonExistentTarget)
            XCTFail("copying into a non-existent path under a case-differing spelling of the source must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), ["first.txt", "second.txt"])
    }

    func test_CopyAndMove_SymlinkToDirectory_IntoItsTargetDirectory_Succeeds() async throws {
        let copyLink = base.appendingPathComponent("copy-link")
        let moveLink = base.appendingPathComponent("move-link")
        try FileManager.default.createSymbolicLink(at: copyLink, withDestinationURL: source)
        try FileManager.default.createSymbolicLink(at: moveLink, withDestinationURL: source)
        let copyItem = FileItem(id: copyLink.path, url: copyLink, name: "copy-link", displayName: "copy-link",
                                kind: .symbolicLink, size: nil, modificationDate: nil,
                                typeDescription: "Alias", isHidden: false, isDirectoryLike: false)
        let moveItem = FileItem(id: moveLink.path, url: moveLink, name: "move-link", displayName: "move-link",
                                kind: .symbolicLink, size: nil, modificationDate: nil,
                                typeDescription: "Alias", isHidden: false, isDirectoryLike: false)

        let service = FileOperationService()
        let copied = try await service.copy(items: [copyItem], to: source)
        XCTAssertEqual(copied, 1)
        let copiedLink = source.appendingPathComponent("copy-link")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copiedLink.path), source.path)

        let moved = try await service.move(items: [moveItem], to: source)
        XCTAssertEqual(moved, 1)
        let movedLink = source.appendingPathComponent("move-link")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: movedLink.path), source.path)
        XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: moveLink.path))
    }

    func test_Move_AlreadyCancelledExactMove_DoesNotMutateSourceOrDestination() async throws {
        let source = try XCTUnwrap(source)
        let destination = try XCTUnwrap(destination)
        let item = FileItem(id: source.path, url: source, name: "tree", displayName: "tree",
                            kind: .directory, size: nil, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileOperationService().move(item: item, toExactDestination: destination)
        }

        do {
            _ = try await task.value
            XCTFail("A cancelled move must not run its atomic fast path")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func test_ExactMoveRejectsNestedExistingTargetBeforeAskingAboutOverwrite() async throws {
        let nested = source.appendingPathComponent("first.txt")
        let item = FileItem(id: source.path, url: source, name: "tree", displayName: "tree", kind: .directory,
                            size: nil, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: true)
        do {
            _ = try await FileOperationService().move(item: item, toExactDestination: nested, conflictResolver: { _, _ in
                XCTFail("an impossible destination must not offer overwrite, skip or rename")
                return FileOperationConflictDecision(resolution: .skip, applyToAll: false)
            })
            XCTFail("nested destination must be refused")
        } catch let error as FileOperationError {
            XCTAssertEqual(error.message, String(localized: "A folder cannot be moved into itself"))
        }
        XCTAssertEqual(try Data(contentsOf: nested), Data("first".utf8))
    }

    func test_CrossVolumeCancelAfterPublishingNamesBothCopiesAndTheKeptOldDestination() async throws {
        let from = try XCTUnwrap(source), to = try XCTUnwrap(destination)
        try Data("old".utf8).write(to: to)
        let service = FileOperationService(volumeComparison: { _, _ in false }, renameEntry: { item, parent, name, replacing in
            try POSIXFileSystem.rename(item, toParent: parent, name: name, replacing: replacing)
            if parent.standardizedFileURL.path == to.deletingLastPathComponent().standardizedFileURL.path && name == to.lastPathComponent {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        })
        let run = Task { try await service.performTransactionalMove(from: from, to: to, replacingExisting: true) }
        let outcome = await run.result
        guard case .failure(let error) = outcome else { return XCTFail("expected the cancellation report") }
        let message = try XCTUnwrap((error as? FileOperationError)?.message)
        XCTAssertTrue(message.contains(String(localized: "Move cancelled. The source remains at “\(from.path)” and the copy at “\(to.path)”.")), message)
        let backup = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: to.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".sudocommander-inprogress-") })
        XCTAssertTrue(message.contains(backup.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: backup), Data("old".utf8))
        for folder in [from, to] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("first.txt")), Data("first".utf8))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("second.txt")), Data("second".utf8))
        }
    }

    func test_Move_SourcePathReboundDuringRollback_PreservesOriginalInStaging() async throws {
        try Data("old destination".utf8).write(to: destination)
        let rebound = ReboundSourceRenamer(source: source, destination: destination)
        let service = FileOperationService(volumeComparison: { _, _ in true }, renameEntry: rebound.rename)
        var recoveryError: FileOperationError?

        do {
            try await service.performTransactionalMove(from: source, to: destination, replacingExisting: true)
            XCTFail("Injected promotion failure must be reported")
        } catch let error as FileOperationError {
            recoveryError = error
        }

        XCTAssertEqual(try Data(contentsOf: source), Data("new occupant".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("old destination".utf8))
        let stages = try FileManager.default.contentsOfDirectory(
            at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix(".sudocommander-inprogress-") }
        XCTAssertEqual(stages.count, 1)
        let stage = try XCTUnwrap(stages.first)
        // A user must be told where the sole copy of the original source lives.
        // Assert the path, not English UI text, so German tests work too.
        XCTAssertTrue(try XCTUnwrap(recoveryError).localizedDescription.contains(stage.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("second.txt")), Data("second".utf8))
    }

    /// A failed item left the only copy of its original under a hidden name.
    /// A cancel at the next item must still name it, not end in a bare
    /// cancellation that drops the line.
    func test_Move_CancelledAfterAnItemKeptItsOriginalHidden_StillNamesIt() async throws {
        let destinationFolder = destination.deletingLastPathComponent()
        try Data("old destination".utf8).write(to: destination)
        let other = base.appendingPathComponent("source/other.txt")
        try Data("other".utf8).write(to: other)
        try Data("existing other".utf8).write(to: destinationFolder.appendingPathComponent("other.txt"))
        let rebound = ReboundSourceRenamer(source: source, destination: destination)
        let service = FileOperationService(volumeComparison: { _, _ in true }, renameEntry: rebound.rename)
        var asked = 0
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            asked += 1
            // Overwrite for the first item; cancel when asked about the second.
            return asked == 1 ? FileOperationConflictDecision(resolution: .overwrite, applyToAll: false) : nil
        }

        do {
            _ = try await service.move(urls: [source, other], to: destinationFolder, conflictResolver: resolver)
            XCTFail("the cancel must end the move")
        } catch let error as FileOperationError {
            let stage = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: destinationFolder.path)
                .first { $0.hasPrefix(".sudocommander-inprogress-") })
            XCTAssertTrue(error.message.contains(stage), "the kept original is named: \(error.message)")
            let heading = String(localized: "\(String(localized: "Move")) cancelled · Last position \(2) of \(2)")
            XCTAssertTrue(error.message.hasPrefix(heading), error.message)
        }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try Data(contentsOf: other), Data("other".utf8), "the second item was not moved")
    }

    /// F6 on one folder with a new name merges into an existing folder. A child
    /// that failed left its original under a hidden name; a cancel before the
    /// next child must still name it.
    func test_MoveToExactDestination_CancelledInAMerge_NamesTheOriginalKeptHidden() async throws {
        // The merge handles the children in the order the folder lists them:
        // the first one fails, and the cancel arrives before the second.
        let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: [])
        XCTAssertEqual(children.count, 2)
        let failing = try XCTUnwrap(children.first)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let old = Date().addingTimeInterval(-86_400)   // older than the source: no question about a newer file
        for child in children {
            let existing = destination.appendingPathComponent(child.lastPathComponent)
            try Data("old".utf8).write(to: existing)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: existing.path)
        }
        let rebound = ReboundSourceRenamer(source: failing,
                                           destination: destination.appendingPathComponent(failing.lastPathComponent))
        let service = FileOperationService(volumeComparison: { _, _ in true }, renameEntry: { item, parent, name, replacing in
            do {
                try rebound.rename(item, parent: parent, name: name, replacing: replacing)
            } catch {
                withUnsafeCurrentTask { $0?.cancel() }   // the user cancels right after the failure
                throw error
            }
        })
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)   // merge the folder
        }
        let item = FileItem(id: source.path, url: source, name: "tree", displayName: "tree", kind: .directory,
                            size: nil, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: true)
        let target = destination!

        let move = Task { try await service.move(item: item, toExactDestination: target, conflictResolver: resolver) }
        let result = await move.result

        guard case .failure(let error) = result else { return XCTFail("the cancel must end the move") }
        let message = try XCTUnwrap((error as? FileOperationError)?.message, "not a bare cancellation: \(error)")
        let stage = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: destination.path)
            .first { $0.hasPrefix(".sudocommander-inprogress-") }, "the original of the failed child is kept hidden")
        XCTAssertTrue(message.contains(stage), "the kept original is named: \(message)")
        let heading = String(localized: "\(String(localized: "Move")) cancelled · Last position \(1) of \(1)")
        XCTAssertTrue(message.hasPrefix(heading), message)
        let untouched = children[1]
        XCTAssertTrue(FileManager.default.fileExists(atPath: untouched.path), "the second child was not moved")
    }

    func test_Move_DanglingDestinationLinkWithoutOverwrite_LeavesBothEntriesUntouched() async throws {
        try FileManager.default.createSymbolicLink(
            at: destination, withDestinationURL: base.appendingPathComponent("missing-target"))
        let service = FileOperationService(volumeComparison: { _, _ in true })

        do {
            try await service.performTransactionalMove(from: source, to: destination, replacingExisting: false)
            XCTFail("A dangling destination link still occupies its own entry")
        } catch is FileOperationError {
            // Conflict must be detected before staging or moving the source.
        }

        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeSymbolicLink)
    }

    func test_Copy_OverwriteTargetBecomesFolderBeforeSwap_KeepsFolder() async throws {
        let file = base.appendingPathComponent("source/doc.txt")
        let target = base.appendingPathComponent("destination/doc.txt")
        try Data("new".utf8).write(to: file)
        try Data("old".utf8).write(to: target)
        let manager = DestinationTypeSwapFileManager(destination: target, trash: base.appendingPathComponent("trash"))
        let service = FileOperationService(fileManager: manager)
        let resolver: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }

        do {
            try await service.copy(url: file, toExactDestination: target, conflictResolver: resolver)
            XCTFail("A folder that appeared at the target must not be replaced")
        } catch is FileOperationBatchError {
            // Expected: folder protection.
        }

        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("keep.txt")), Data("keep".utf8))
        XCTAssertTrue(manager.trashed.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path), ["doc.txt"])
    }

    func test_Move_OverwriteTargetBecomesFolderBeforeSwap_KeepsFolderAndSource() async throws {
        try Data("old destination".utf8).write(to: destination)
        let manager = DestinationTypeSwapFileManager(destination: destination, trash: base.appendingPathComponent("trash"))
        let service = FileOperationService(fileManager: manager, volumeComparison: { _, _ in true })

        do {
            try await service.performTransactionalMove(from: source, to: destination, replacingExisting: true)
            XCTFail("A folder that appeared at the target must not be replaced")
        } catch is FileOperationError {
            // Expected: folder protection.
        }

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("keep.txt")), Data("keep".utf8))
        XCTAssertTrue(manager.trashed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["tree"])
    }
}

/// Replaces the destination file with a non-empty folder immediately before
/// the service renames the old version aside — the latest point at which a
/// concurrent writer can change the entry type. Trash goes to a test folder.
private final class DestinationTypeSwapFileManager: FileManager, @unchecked Sendable {
    let destination: URL
    let trash: URL
    private(set) var trashed: [URL] = []
    private var swapped = false

    init(destination: URL, trash: URL) {
        self.destination = destination
        self.trash = trash
        super.init()
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if !swapped, srcURL.standardizedFileURL.path == destination.standardizedFileURL.path {
            swapped = true
            try super.removeItem(at: destination)
            try super.createDirectory(at: destination, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: destination.appendingPathComponent("keep.txt"))
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }

    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        trashed.append(url)
        try super.createDirectory(at: trash, withIntermediateDirectories: true)
        let target = trash.appendingPathComponent(UUID().uuidString)
        try super.moveItem(at: url, to: target)
        outResultingURL?.pointee = target as NSURL
    }
}

/// Models a race through the service's rename seam: the source is staged,
/// then another process re-creates the source path, and the promote fails.
private final class ReboundSourceRenamer: @unchecked Sendable {
    let source: URL
    let destination: URL
    private var stagedSource: URL?

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    func rename(_ srcURL: URL, parent: URL, name: String, replacing: Bool) throws {
        let dstURL = parent.appendingPathComponent(name)
        if srcURL == source {
            try POSIXFileSystem.rename(srcURL, toParent: parent, name: name, replacing: replacing)
            stagedSource = dstURL
            try Data("new occupant".utf8).write(to: source)
        } else if srcURL == stagedSource && dstURL == destination {
            throw CocoaError(.fileWriteNoPermission)
        } else {
            try POSIXFileSystem.rename(srcURL, toParent: parent, name: name, replacing: replacing)
        }
    }
}

/// Models removeItem's documented non-atomic recursive behavior: one child
/// is already removed when an I/O or permission error interrupts the walk.
private final class PartialRemovalFileManager: FileManager, @unchecked Sendable {
    let source: URL

    init(source: URL) {
        self.source = source
        super.init()
    }

    override func removeItem(at url: URL) throws {
        if url == source {
            try super.removeItem(at: source.appendingPathComponent("first.txt"))
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: url)
    }
}

/// The single-root lift after Extract (`ArchiveService.liftingSingleRootFolder`)
/// moves the user's extracted files: content beside the root folder must survive, and
/// a move that fails must leave the content where the user finds it.
final class SingleRootLiftTests: XCTestCase {
    /// An extraction folder "x" in a fresh fixture folder, holding the root folder "proj"
    /// with "a.txt" ("a"). A read-only root gets its write permission back before the
    /// fixture is removed (teardown blocks run last-registered first).
    private func singleRootExtraction(readOnlyRoot: Bool = false) throws -> (parent: URL, extraction: URL, root: URL) {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("single-root-\(UUID().uuidString)")
        let extraction = parent.appendingPathComponent("x", isDirectory: true)
        let root = extraction.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        guard readOnlyRoot else { return (parent, extraction, root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        addTeardownBlock {
            let enumerator = FileManager.default.enumerator(at: parent, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        return (parent, extraction, root)
    }

    /// Dotfiles beside a single visible root folder are content, not metadata: the
    /// extraction stays nested. The lift used to skip every name starting with "."
    /// and then deleted them with its staging folder while reporting success.
    func test_LiftingSingleRootFolder_HiddenEntriesBesideTheRoot_StaysNestedAndKeepsThem() throws {
        let (parent, extraction, root) = try singleRootExtraction()
        try FileManager.default.createDirectory(at: extraction.appendingPathComponent(".ssh"), withIntermediateDirectories: false)
        try Data("key".utf8).write(to: extraction.appendingPathComponent(".ssh/id"))
        try Data("ignore".utf8).write(to: extraction.appendingPathComponent(".gitignore"))

        let result = try ArchiveService.liftingSingleRootFolder(of: extraction)

        XCTAssertEqual(result.standardizedFileURL.path, extraction.standardizedFileURL.path, "nothing is lifted")
        XCTAssertEqual(try? Data(contentsOf: extraction.appendingPathComponent(".gitignore")), Data("ignore".utf8))
        XCTAssertEqual(try? Data(contentsOf: extraction.appendingPathComponent(".ssh/id")), Data("key".utf8))
        XCTAssertEqual(try? Data(contentsOf: root.appendingPathComponent("a.txt")), Data("a".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["x"], "no staging folder is left")
    }

    /// Finder's ".DS_Store" and the "__MACOSX" folder of Mac ZIPs are no content: the
    /// root folder is still lifted, and the metadata goes with the staging folder.
    func test_LiftingSingleRootFolder_OnlyFinderMetadataBesideTheRoot_LiftsTheRoot() throws {
        let (parent, extraction, _) = try singleRootExtraction()
        try FileManager.default.createDirectory(at: extraction.appendingPathComponent("__MACOSX/proj"),
                                                withIntermediateDirectories: true)
        try Data("apple double".utf8).write(to: extraction.appendingPathComponent("__MACOSX/proj/._a.txt"))
        try Data("finder".utf8).write(to: extraction.appendingPathComponent(".DS_Store"))

        let result = try ArchiveService.liftingSingleRootFolder(of: extraction)

        XCTAssertEqual(result.standardizedFileURL.path, parent.appendingPathComponent("proj").standardizedFileURL.path)
        XCTAssertEqual(try? Data(contentsOf: result.appendingPathComponent("a.txt")), Data("a".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["proj"],
                       "the extraction folder and its metadata are gone")
    }

    /// bsdtar restores a read-only (0555) root folder, and a folder without write
    /// permission cannot move to another parent (EACCES — its ".." entry would
    /// change). Everything is extracted, so the result stays nested without an error.
    func test_LiftingSingleRootFolder_ReadOnlyRoot_StaysNestedWithoutError() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores folder permissions")
        let (parent, extraction, root) = try singleRootExtraction(readOnlyRoot: true)

        var result: URL?
        XCTAssertNoThrow(result = try ArchiveService.liftingSingleRootFolder(of: extraction))

        XCTAssertEqual(result?.standardizedFileURL.path, extraction.standardizedFileURL.path, "the extraction stays nested")
        XCTAssertEqual(try? Data(contentsOf: root.appendingPathComponent("a.txt")), Data("a".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["x"], "no staging folder is left")
    }

    /// When the root folder cannot move and the extraction folder cannot get its name
    /// back either (here: the name was taken meanwhile), the error says where the
    /// extracted content is: in the hidden staging folder.
    func test_LiftingSingleRootFolder_RollbackFails_ErrorNamesTheStagingFolder() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores folder permissions")
        let (parent, extraction, _) = try singleRootExtraction(readOnlyRoot: true)

        XCTAssertThrowsError(try ArchiveService.liftingSingleRootFolder(of: extraction, afterParking: {
            FileManager.default.createFile(atPath: parent.appendingPathComponent("x").path, contents: Data())
        })) { error in
            let stagingName = (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?
                .first { $0.hasPrefix(".sudocommander-inprogress-") }
            guard let stagingName else { return XCTFail("the content stays in the staging folder") }
            let staging = parent.appendingPathComponent(stagingName)
            XCTAssertTrue(error.localizedDescription.contains(staging.path), error.localizedDescription)
            XCTAssertEqual(try? Data(contentsOf: staging.appendingPathComponent("proj/a.txt")), Data("a".utf8))
        }
    }

    // MARK: - Free names: a dangling symbolic link occupies its name

    /// `fileExists(atPath:)` follows links and called a dangling link's name free;
    /// the exclusive create or rename under that name then failed (EEXIST).
    func test_FreeLocalURL_DanglingSymlinks_CountAsTaken() throws {
        let (parent, _, _) = try singleRootExtraction()
        for name in ["proj", "proj 2"] {
            try FileManager.default.createSymbolicLink(atPath: parent.appendingPathComponent(name).path,
                                                       withDestinationPath: "absent")
        }

        XCTAssertEqual(try AppViewModel.freeLocalURL(dir: parent, name: "proj").lastPathComponent, "proj 3")
    }

    /// The lift picks its target the same way: a dangling link with the root folder's
    /// name next to the extraction makes the result "proj 2" instead of a failed rename.
    func test_LiftingSingleRootFolder_DanglingLinkWithTheRootName_LiftsUnderAFreeName() throws {
        let (parent, extraction, _) = try singleRootExtraction()
        let link = parent.appendingPathComponent("proj")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "absent")

        let result = try ArchiveService.liftingSingleRootFolder(of: extraction)

        XCTAssertEqual(result.lastPathComponent, "proj 2")
        XCTAssertEqual(try? Data(contentsOf: result.appendingPathComponent("a.txt")), Data("a".utf8))
        XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "absent", "the link is untouched")
    }

    func test_MergeCopyAndTopLevelCopy_SkipFIFOWithoutENOENT() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fifo-merge-\(UUID().uuidString)")
        let srcDir = root.appendingPathComponent("src/repo", isDirectory: true)
        let dstDir = root.appendingPathComponent("dst/repo", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try Data("v2".utf8).write(to: srcDir.appendingPathComponent("readme.txt"))
        XCTAssertEqual(mkfifo(srcDir.appendingPathComponent("ipc.sock").path, 0o600), 0)

        let service = FileOperationService()
        let repoItem = FileItem(id: srcDir.path, url: srcDir, name: "repo", displayName: "repo",
                                kind: .directory, size: nil, modificationDate: nil,
                                typeDescription: "", isHidden: false, isDirectoryLike: true)
        let mergeAll: FileOperationService.ConflictResolver = { _, _ in
            FileOperationConflictDecision(resolution: .overwrite, applyToAll: false)
        }
        let merged = try await service.copy(items: [repoItem], to: root.appendingPathComponent("dst"), conflictResolver: mergeAll)
        XCTAssertEqual(merged, 1)
        XCTAssertEqual(try String(contentsOf: dstDir.appendingPathComponent("readme.txt"), encoding: .utf8), "v2")
        XCTAssertEqual(service.skippedSpecialFiles, ["repo/ipc.sock"])

        let topFIFO = FileItem(id: srcDir.appendingPathComponent("ipc.sock").path,
                               url: srcDir.appendingPathComponent("ipc.sock"),
                               name: "ipc.sock", displayName: "ipc.sock",
                               kind: .other, size: nil, modificationDate: nil,
                               typeDescription: "", isHidden: false, isDirectoryLike: false)
        let topCount = try await service.copy(items: [topFIFO], to: root.appendingPathComponent("dst"))
        XCTAssertEqual(topCount, 0)
        XCTAssertEqual(service.skippedSpecialFiles, ["ipc.sock"])
    }

    func test_ConflictBatch_FolderMergeApplyToAll_StillPromptsForSubsequentFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("batch-scope-\(UUID().uuidString)")
        let src = root.appendingPathComponent("src", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("DirA"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst.appendingPathComponent("DirA"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try Data("from-src".utf8).write(to: src.appendingPathComponent("notes.txt"))
        try Data("keep-dst".utf8).write(to: dst.appendingPathComponent("notes.txt"))

        var promptedNames: [String] = []
        let resolver: FileOperationService.ConflictResolver = { srcURL, _ in
            promptedNames.append(srcURL.lastPathComponent)
            if srcURL.lastPathComponent == "DirA" {
                return FileOperationConflictDecision(resolution: .overwrite, applyToAll: true)
            }
            return FileOperationConflictDecision(resolution: .skip, applyToAll: false)
        }
        _ = try await FileOperationService().copy(
            urls: [src.appendingPathComponent("DirA"), src.appendingPathComponent("notes.txt")],
            to: dst,
            conflictResolver: resolver)
        XCTAssertEqual(promptedNames, ["DirA", "notes.txt"],
                       "Folder Merge + Apply to all must not silently overwrite subsequent top-level files")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("notes.txt"), encoding: .utf8), "keep-dst")
    }

    func test_Rename_OntoExistingHardLink_FailsAtomicallyWithoutTouchingSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-hl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real.txt")
        let hard = root.appendingPathComponent("hard.txt")
        try Data("payload".utf8).write(to: real)
        try FileManager.default.linkItem(at: real, to: hard)
        let item = FileItem(id: real.path, url: real, name: "real.txt", displayName: "real.txt",
                            kind: .regularFile, size: 7, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: false)
        XCTAssertThrowsError(try FileOperationService().rename(item: item, to: "hard.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["hard.txt", "real.txt"])
    }

    func test_NonConflictingURL_ClampsTo255UTF8Bytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("namemax-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let longName = String(repeating: "a", count: 251) + ".txt"   // 255 bytes
        let existing = root.appendingPathComponent(longName)
        try Data("x".utf8).write(to: existing)

        let service = FileOperationService()
        let next = try service.nonConflictingURL(for: existing)
        XCTAssertLessThanOrEqual(next.lastPathComponent.utf8.count, 255)
        XCTAssertTrue(next.lastPathComponent.hasSuffix(" 2.txt"))
        let dup = try service.nonConflictingDuplicateURL(for: existing)
        XCTAssertLessThanOrEqual(dup.lastPathComponent.utf8.count, 255)
    }
}
