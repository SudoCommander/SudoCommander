import Foundation
import ObjectiveC
import XCTest

/// Principal class of the test bundle (`INFOPLIST_KEY_NSPrincipalClass`): keeps
/// the test run out of the user's Trash.
///
/// The file operations under test move replaced and deleted files with
/// `FileManager.trashItem`. For the temp folders of the tests that was the
/// user's real Trash: every run left dozens of test files there.
/// XCTest creates this class once, before the first test; it swaps
/// `trashItem` for the whole test process (``route(for:)``):
/// - an item in the temp folder, on the temp folder's volume — a test
///   fixture — moves into a private test Trash there, removed when the bundle
///   finishes normally (best effort; an aborted run leaves it in `$TMPDIR`);
/// - everything else keeps the real Trash: a disk image mounted inside the
///   temp folder (`TrashOnFreshVolumeTests`, its Trash leaves with the image),
///   and a real file someone trashes in the test host's window — it stays
///   recoverable instead of being deleted with the test Trash.
/// Subclasses that override `trashItem` and call `super` reach the swap.
@objc(SCTestTrashGuard)
final class TestTrashGuard: NSObject, XCTestObservation {
    /// Receives the temp-folder fixtures that the tests move to the Trash.
    static let trashRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("SudoCommanderTests-Trash-\(ProcessInfo.processInfo.processIdentifier)",
                                isDirectory: true)
    /// Whether `trashItem` is swapped in this process.
    private(set) static var isInstalled = false
    /// Keeps the observer alive for the whole run.
    private static var instance: TestTrashGuard?

    /// Where a `trashItem` call goes.
    enum Route: Equatable { case testTrash, original }

    /// The temp folder with symlinks resolved (`/var` → `/private/var`).
    private static let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
    private static let tempVolume = volumeIdentifier(of: tempRoot)

    private static func volumeIdentifier(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }

    override init() {
        super.init()
        Self.install()
        Self.instance = self
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    private static func install() {
        guard !isInstalled else { return }
        guard let original = class_getInstanceMethod(
                FileManager.self, #selector(FileManager.trashItem(at:resultingItemURL:))),
              let replacement = class_getInstanceMethod(
                FileManager.self, #selector(FileManager.sc_testTrashItem(at:resultingItemURL:)))
        else {
            // Fatal on purpose: running on would move test files into the user's Trash.
            fatalError("TestTrashGuard cannot swap FileManager.trashItem — stopping the test run.")
        }
        method_exchangeImplementations(original, replacement)
        isInstalled = true
    }

    /// Where trashing `url` goes: the test Trash only for an item in the temp
    /// folder on the temp folder's volume. The parent is resolved; the last
    /// component stays as it is, so a symbolic link is trashed as a link.
    static func route(for url: URL) -> Route {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let inTemp = parent.path == tempRoot.path || parent.path.hasPrefix(tempRoot.path + "/")
        guard inTemp else { return .original }
        if let tempVolume, let volume = volumeIdentifier(of: parent), !volume.isEqual(tempVolume) {
            return .original   // a disk image mounted inside the temp folder: its own Trash
        }
        return .testTrash
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        try? FileManager.default.removeItem(at: Self.trashRoot)
    }
}

extension FileManager {
    /// Test stand-in for `trashItem(at:resultingItemURL:)`, swapped in by
    /// ``TestTrashGuard``. After the swap, calling this selector runs the
    /// original `trashItem`.
    @objc dynamic func sc_testTrashItem(at url: URL,
                                        resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        guard TestTrashGuard.route(for: url) == .testTrash else {
            try sc_testTrashItem(at: url, resultingItemURL: outResultingURL)
            return
        }
        // FileManager.default, not self: a test subclass may refuse folders or moves.
        let folder = TestTrashGuard.trashRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        outResultingURL?.pointee = target as NSURL
    }
}

/// The guard itself: test fixtures end in the test Trash, never in the
/// user's; everything else keeps the real Trash.
final class TestTrashGuardTests: XCTestCase {
    /// The full suite carries this check, so a lost principal-class setting
    /// fails the gate even though single selected tests would not notice.
    func test_TestBundle_NamesTheGuardAsPrincipalClass() {
        let principal = Bundle(for: TestTrashGuardTests.self).object(forInfoDictionaryKey: "NSPrincipalClass") as? String
        XCTAssertEqual(principal, "SCTestTrashGuard")
        XCTAssertTrue(TestTrashGuard.isInstalled)
    }

    /// The routing decision, without moving anything.
    func test_Route_TempFixtureToTestTrash_OtherPathsToTheRealTrash() {
        let temp = FileManager.default.temporaryDirectory
        XCTAssertEqual(TestTrashGuard.route(for: temp.appendingPathComponent("fixture.txt")), .testTrash)
        XCTAssertEqual(TestTrashGuard.route(for: temp.appendingPathComponent("a/b/fixture.txt")), .testTrash)
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(TestTrashGuard.route(for: home.appendingPathComponent("Documents/real-file.txt")), .original,
                       "a real file keeps the recoverable Trash")
        XCTAssertEqual(TestTrashGuard.route(for: URL(fileURLWithPath: "/Volumes/Other/file.txt")), .original)
    }

    func test_TrashItem_TempFixture_StaysInTheTestTrash() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString).txt")
        // Checked first: without the guard the call below would reach the real Trash.
        guard TestTrashGuard.isInstalled, TestTrashGuard.route(for: file) == .testTrash else {
            XCTFail("TestTrashGuard is not installed or does not route temp fixtures — is INFOPLIST_KEY_NSPrincipalClass set?")
            return
        }
        try "x".write(to: file, atomically: true, encoding: .utf8)

        var result: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &result)

        let trashed = try XCTUnwrap(result as URL?)
        XCTAssertTrue(trashed.path.hasPrefix(TestTrashGuard.trashRoot.path), trashed.path)
        XCTAssertEqual(trashed.lastPathComponent, file.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Like the real `trashItem`, a missing entry fails.
    func test_TrashItem_MissingEntry_Throws() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        guard TestTrashGuard.isInstalled, TestTrashGuard.route(for: missing) == .testTrash else {
            XCTFail("TestTrashGuard is not installed")
            return
        }
        XCTAssertThrowsError(try FileManager.default.trashItem(at: missing, resultingItemURL: nil))
    }
}
