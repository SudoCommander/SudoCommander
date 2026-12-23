import Foundation
import XCTest
@testable import SudoCommander

/// Exercise the public scan and execution boundary, including the interval spent copying.
final class SyncPreviewTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncPreview-\(UUID())")
    private var left: URL { root.appendingPathComponent("A") }
    private var right: URL { root.appendingPathComponent("B") }
    private let manager = FileManager.default

    override func setUpWithError() throws {
        for url in [left, right] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        try manager.removeItem(at: root)
    }

    private func write(_ base: URL, _ name: String, _ text: String) throws {
        let url = base.appendingPathComponent(name)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func plan(_ scope: SyncScope = .oneWay(.leftToRight), mode: SyncCompareMode = .quick) async throws -> [SyncEntry] {
        let result = try await DirectorySynchronizer.makePlan(left: left, right: right, scope: scope, mode: mode)
        XCTAssertTrue(result.readWarnings.isEmpty)
        XCTAssertFalse(result.entries.isEmpty)
        return result.entries
    }

    private func expectRejected(_ entries: [SyncEntry], io: DirectorySynchronizer.StagingIO = .init()) async throws {
        let result = try await DirectorySynchronizer.execute(entries: entries, left: left, right: right, trash: { _ in
            XCTFail("An outdated selection reached the Trash")
        }, stagingIO: io)
        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failures.map(\.path).sorted(), entries.map(\.relativePath).sorted())
        for dir in [left, right] {
            let leftovers = try manager.contentsOfDirectory(atPath: dir.path).filter(DirectorySynchronizer.isOwnArtifact(named:))
            XCTAssertEqual(leftovers, [])
        }
    }

    private func deniedSourceMessage(_ name: String) -> String {
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        return german ? "Keine Berechtigung, die Quelldatei „\(name)“ zu lesen."
                      : "No permission to read the source file “\(name)”."
    }

    func testUnreadableFileNamesSourceAndKeepsOtherCopies() async throws {
        let name = "OhneLeserecht.txt"
        let locked = left.appendingPathComponent(name)
        try write(left, "A.txt", "first")
        try write(left, name, "cannot read")
        try write(left, "Z.txt", "last")
        XCTAssertEqual(chmod(locked.path, 0o200), 0)
        XCTAssertEqual(chmod(right.path, 0o700), 0)
        XCTAssertThrowsError(try Data(contentsOf: locked))
        let selected = try await plan().filter(\.isSelected)
        XCTAssertEqual(selected.count, 3)
        let result = try await DirectorySynchronizer.execute(entries: selected, left: left, right: right)
        XCTAssertEqual(result.doneCount, 2)
        XCTAssertEqual(result.failureRows.map(\.path), [name])
        XCTAssertEqual(result.failureRows.first?.message, deniedSourceMessage(name))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: right.path).sorted(), ["A.txt", "Z.txt"])
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("A.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("Z.txt")), Data("last".utf8))
    }

    func testReverseReplacementReadDenialKeepsOldFile() async throws {
        let name = "Right.txt"
        try write(right, name, "unreadable source")
        try write(left, name, "old")
        XCTAssertEqual(chmod(right.appendingPathComponent(name).path, 0o200), 0)
        let entries = try await plan(.oneWay(.rightToLeft))
        XCTAssertEqual(entries.first?.action, .replace)
        let result = try await DirectorySynchronizer.execute(entries: entries, left: left, right: right, trash: { _ in
            XCTFail("An unreadable source must never displace the target")
        })
        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failureRows.map(\.message), [deniedSourceMessage(name)])
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: left.path), [name])
        XCTAssertEqual(try Data(contentsOf: left.appendingPathComponent(name)), Data("old".utf8))
    }

    func testUnwritableDestinationDoesNotBlameSourceOrFollowLink() async throws {
        try write(left, "Test.txt", "readable")
        let locked = root.appendingPathComponent("locked.txt")
        try write(root, "locked.txt", "unreadable")
        XCTAssertEqual(chmod(locked.path, 0o200), 0)
        let link = left.appendingPathComponent("Alias")
        try manager.createSymbolicLink(at: link, withDestinationURL: locked)
        XCTAssertEqual(chmod(right.path, 0o500), 0)
        defer { _ = chmod(right.path, 0o700) }
        let entries = try await plan()
        let result = try await DirectorySynchronizer.execute(entries: entries, left: left, right: right)
        XCTAssertEqual(result.doneCount, 0)
        XCTAssertEqual(result.failureRows.map(\.path).sorted(), ["Alias", "Test.txt"])
        for row in result.failureRows {
            XCTAssertNotEqual(row.message, deniedSourceMessage(row.path))
        }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: right.path).isEmpty)
    }

    func testChangedSourceAndUnrelatedErrorsKeepOriginalDiagnostic() async throws {
        let name = "Item.txt"
        let file = left.appendingPathComponent(name)
        try write(left, name, "original")
        let entries = try await plan()
        try manager.moveItem(at: file, to: root.appendingPathComponent(name))
        try write(left, name, "different")
        XCTAssertEqual(chmod(file.path, 0o200), 0)
        let denied = CocoaError(.fileWriteNoPermission)
        let original = try XCTUnwrap(entries.first)
        XCTAssertEqual(original.copyError(denied, source: file) as? CocoaError, denied)
        let current = try await plan()
        let full = CocoaError(.fileWriteOutOfSpace)
        XCTAssertEqual(try XCTUnwrap(current.first).copyError(full, source: file) as? CocoaError, full)
    }

    func testEditedDestinationAndUnchangedSibling() async throws {
        try write(left, "x", "copy")
        try write(right, "x", "orig")
        try write(left, "sibling", "other")
        let path = right.appendingPathComponent("x")
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123)], ofItemAtPath: path.path)
        let entries = try await plan()
        XCTAssertTrue(entries.contains { $0.relativePath == "x" && $0.isSelected && $0.action == .replace })
        let original = try manager.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber
        try write(right, "x", "externally edited")
        XCTAssertEqual(try manager.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber, try XCTUnwrap(original))
        let result = try await DirectorySynchronizer.execute(entries: entries, left: left, right: right, trash: { _ in
            XCTFail("The edit must remain at its original path")
        })
        XCTAssertEqual(result.doneCount, 1)
        XCTAssertEqual(result.failures.map(\.path), ["x"])
        XCTAssertEqual(try Data(contentsOf: path), Data("externally edited".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("sibling")), Data("other".utf8))
    }

    func testReverseConflictWithReplacedFileOfSameSizeAndDate() async throws {
        try write(left, "x", "left")
        try write(right, "x", "send")
        var entries = try await plan(.both, mode: .deep)
        XCTAssertEqual(entries.map(\.action), [.conflict])
        entries[0].direction = .rightToLeft
        entries[0].isSelected = true
        let path = left.appendingPathComponent("x")
        let before = try manager.attributesOfItem(atPath: path.path)
        try manager.moveItem(at: path, to: root.appendingPathComponent("old"))
        try write(left, "x", "edit")
        try manager.setAttributes([.modificationDate: try XCTUnwrap(before[.modificationDate])], ofItemAtPath: path.path)
        try await expectRejected(entries)
        XCTAssertEqual(try Data(contentsOf: path), Data("edit".utf8))
    }

    func testDestinationChangesWhileStaging() async throws {
        try write(left, "x", "new version")
        try write(right, "x", "old")
        let entries = try await plan()
        let io = DirectorySynchronizer.StagingIO(copy: { source, staging in
            try self.manager.copyItem(at: source, to: staging)
            try self.write(self.right, "x", "external version")
        })
        try await expectRejected(entries, io: io)
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("x")), Data("external version".utf8))
    }

    func testMirrorProtectsEditedFilesSubtreesAndNewCounterparts() async throws {
        try write(right, "extra", "one")
        try write(right, "tree/deep/file", "one")
        try write(right, "counterpart", "one")
        let entries = try await plan()
        XCTAssertEqual(entries.filter { $0.action == .deleteExtra }.count, 3)
        try write(right, "extra", "two")
        try write(right, "tree/deep/file", "two")
        try write(left, "counterpart", "new")
        try await expectRejected(entries)
    }

    func testChangedLinkAndSourceCannotInheritApproval() async throws {
        let link = right.appendingPathComponent("link")
        try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        try write(left, "new", "one")
        let entries = try await plan()
        try manager.removeItem(at: link)
        try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "another")
        try write(left, "new", "revision")
        try await expectRejected(entries)
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), "another")
        XCTAssertFalse(manager.fileExists(atPath: right.appendingPathComponent("new").path))
    }

    func testReplacedParentsCannotInheritAnAbsentEntry() async throws {
        try write(left, "copy/a", "a")
        try write(right, "delete/b", "b")
        let parents = [right.appendingPathComponent("copy"), left.appendingPathComponent("delete")]
        for url in parents { try manager.createDirectory(at: url, withIntermediateDirectories: false) }
        let entries = try await plan()
        XCTAssertEqual(Set(entries.map(\.relativePath)), ["copy/a", "delete/b"])
        for url in parents {
            try manager.moveItem(at: url, to: root.appendingPathComponent(url.lastPathComponent + "-old"))
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
        }
        try await expectRejected(entries)
    }

    func testDeepSourceEditNeverReachesStaging() async throws {
        try write(left, "tree/deep/file", "one")
        let entries = try await plan()
        try write(left, "tree/deep/file", "updated")
        let io = DirectorySynchronizer.StagingIO(copy: { _, _ in
            XCTFail("Unreviewed descendants must not be copied to the destination volume")
            throw CocoaError(.fileReadUnknown)
        })
        try await expectRejected(entries, io: io)
    }

    func testUnchangedMirrorFolderCanBeTrashed() async throws {
        try write(left, "tree/deep/file", "one")
        let entries = try await plan(.oneWay(.rightToLeft))
        XCTAssertEqual(entries.map(\.action), [.deleteExtra])
        let target = left.appendingPathComponent("tree")
        let result = try await DirectorySynchronizer.execute(entries: entries, left: left, right: right, trash: { url in
            XCTAssertEqual(url.path, target.resolvingSymlinksInPath().path)
            try self.manager.moveItem(at: url, to: self.root.appendingPathComponent("removed"))
        })
        XCTAssertEqual(result.doneCount, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }
}
