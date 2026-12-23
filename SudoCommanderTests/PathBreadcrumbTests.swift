import XCTest
import AppKit
import SwiftUI
@testable import SudoCommander

/// The path editor and the breadcrumb:
/// - `resolveTargetURL` against real folders in the temp directory. No mocks:
///   rejecting paths that do not exist is the point.
/// - `PathCompletion` with a fake lister.
/// - "Go to Folder" opening the editor, and the breadcrumb segments.
final class PathBreadcrumbTests: XCTestCase {
    private var existingDir: URL!
    private var existingFile: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
        existingDir = base.appendingPathComponent("PB-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        existingFile = existingDir.appendingPathComponent("a-file.txt")
        try "hello".write(to: existingFile, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: existingDir)
    }

    // MARK: - "Go to Folder …" (⇧⌘G)

    /// The menu item bumps `editRequest`, and the breadcrumb switches to the
    /// editor. The `onChange` must sit outside the editor branch: that branch
    /// does not exist until editing starts.
    @MainActor
    func test_EditRequest_SwitchesToEditor() async throws {
        func editorField(in view: NSView) -> AutoFocusTextField? {
            (view as? AutoFocusTextField) ?? view.subviews.lazy.compactMap(editorField(in:)).first
        }
        func settle(_ view: NSView) async throws {
            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 20_000_000)
                view.layoutSubtreeIfNeeded()
            }
        }
        let hosting = NSHostingView(rootView: PathBreadcrumb(
            url: existingDir, onNavigate: { _ in }, onCopyPath: {}, editRequest: 0))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await settle(hosting)
        XCTAssertNil(editorField(in: hosting), "segments mode shows no editor field")

        // The same view with a bumped request, as when the app re-renders the toolbar.
        hosting.rootView = PathBreadcrumb(
            url: existingDir, onNavigate: { _ in }, onCopyPath: {}, editRequest: 1)
        try await settle(hosting)
        let field = try XCTUnwrap(editorField(in: hosting), "a bumped editRequest opens the editor")
        XCTAssertEqual(field.stringValue, existingDir.path, "the editor starts with the current path")
    }

    // MARK: - Happy path

    func test_ResolveTargetURL_ExistingDirectory_ReturnsURL() {
        let result = PathBreadcrumb.resolveTargetURL(rawPath: existingDir.path)
        XCTAssertEqual(result?.path, existingDir.standardizedFileURL.path)
    }

    // MARK: - Files and missing paths

    func test_ResolveTargetURL_ExistingFile_ReturnsTheFile() {
        // A file is accepted. The panel then shows its folder with the cursor
        // on the file (`AppViewModel.openLocation`).
        let result = PathBreadcrumb.resolveTargetURL(rawPath: existingFile.path)
        XCTAssertEqual(result?.standardizedFileURL.path, existingFile.standardizedFileURL.path)
    }

    func test_ResolveTargetURL_NonExistentPath_ReturnsNil() {
        let result = PathBreadcrumb.resolveTargetURL(rawPath: "/tmp/does-not-exist-\(UUID().uuidString)")
        XCTAssertNil(result)
    }

    // MARK: - Whitespace + empty

    func test_ResolveTargetURL_EmptyString_ReturnsNil() {
        XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: ""))
    }

    func test_ResolveTargetURL_WhitespaceOnly_ReturnsNil() {
        XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: "   \t\n  "))
    }

    func test_ResolveTargetURL_LeadingTrailingWhitespace_IsTrimmed() {
        let result = PathBreadcrumb.resolveTargetURL(rawPath: "  \(existingDir.path)  ")
        XCTAssertEqual(result?.path, existingDir.standardizedFileURL.path)
    }

    // MARK: - Tilde expansion

    func test_ResolveTargetURL_TildeExpansion_ResolvesHome() {
        // The home folder always exists, so this needs no fixture.
        let result = PathBreadcrumb.resolveTargetURL(rawPath: "~")
        XCTAssertNotNil(result, "~ should expand to the existing home directory")
        XCTAssertEqual(result?.path, FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)
    }

    func test_ResolveTargetURL_TildeWithSubpath_NonExistent_ReturnsNil() {
        let result = PathBreadcrumb.resolveTargetURL(rawPath: "~/does-not-exist-\(UUID().uuidString)")
        XCTAssertNil(result)
    }

    // MARK: - Path normalization

    func test_ResolveTargetURL_WithDotDot_ResolvesParent() {
        let child = existingDir.appendingPathComponent("..\u{0}").path  // contains a NUL byte, used below
        // "existingDir/../" resolves to the temp folder, which exists.
        let parentRoute = existingDir.path + "/../"
        let result = PathBreadcrumb.resolveTargetURL(rawPath: parentRoute)
        XCTAssertNotNil(result, "resolving ../ should lead to the existing parent")
        // A path with a NUL byte must not crash.
        _ = PathBreadcrumb.resolveTargetURL(rawPath: child)
    }

    // MARK: - PathCompletion: gray inline ghost (folders only)

    /// Fake lister: fixed subfolders per directory (no FS dependency).
    private func lister(_ map: [String: [String]]) -> (String) -> [String] {
        { dir in map[dir] ?? [] }
    }

    func test_Ghost_UniqueMatch_CompletesRemainder() {
        let subs = lister(["/Users/me/Work": ["1_Projects", "Archive"]])
        let ghost = PathCompletion.directoryGhost(forTyped: "/Users/me/Work/1_Pro", subdirs: subs)
        XCTAssertEqual(ghost, "jects")
    }

    func test_Ghost_Ambiguous_OnlyCommonPrefix() {
        let subs = lister(["/Users/me/Work": ["Test", "Temp", "Other"]])
        // "Te" → common prefix of Test/Temp is "Te" → no further ghost.
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/Users/me/Work/Te", subdirs: subs), "")
        // "T" → common prefix "Te" → ghost "e".
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/Users/me/Work/T", subdirs: subs), "e")
    }

    func test_Ghost_NoMatch_Empty() {
        let subs = lister(["/Users/me/Work": ["Test"]])
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/Users/me/Work/Zzz", subdirs: subs), "")
    }

    func test_Ghost_HiddenExcludedUnlessDotTyped() {
        let subs = lister(["/x": [".config", ".cache", "code"]])
        // "c" → only "code" (hidden ignored) → ghost "ode".
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/x/c", subdirs: subs), "ode")
        // ".c" → hidden shown; common prefix of .config/.cache = ".c" → no ghost.
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/x/.c", subdirs: subs), "")
        // ".ca" → only ".cache" → ghost "che".
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/x/.ca", subdirs: subs), "che")
    }

    func test_Ghost_NonLocalPaths_Empty() {
        let subs = lister(["/x": ["a"]])
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "sftp://host/p", subdirs: subs), "")
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "relative/p", subdirs: subs), "")
    }

    func test_Ghost_CaseSensitive() {
        let subs = lister(["/x": ["Test"]])
        // Wrong casing → no ghost (predictable, no artifacts).
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/x/te", subdirs: subs), "")
    }

    func test_Accept_UniqueDir_AppendsSlash() {
        let subs = lister(["/Users/me/Work": ["1_Projects"]])
        let result = PathCompletion.accept(typed: "/Users/me/Work/1_Pro", subdirs: subs)
        XCTAssertEqual(result, "/Users/me/Work/1_Projects/")
    }

    func test_Accept_Ambiguous_NoSlash() {
        let subs = lister(["/Users/me/Work": ["Test", "Temp"]])
        let result = PathCompletion.accept(typed: "/Users/me/Work/T", subdirs: subs)
        XCTAssertEqual(result, "/Users/me/Work/Te")   // not a complete folder → no "/"
    }

    func test_Accept_NoGhost_ReturnsTypedUnchanged() {
        let subs = lister(["/Users/me/Work": ["Test"]])
        XCTAssertEqual(PathCompletion.accept(typed: "/Users/me/Work/Zzz", subdirs: subs),
                       "/Users/me/Work/Zzz")
    }

    /// Tab on a fully typed, unambiguous folder name appends "/", so the next
    /// level needs no typed slash.
    func test_Accept_CompleteUniqueFolder_AppendsSlash() {
        let subs = lister(["/x": ["cmpL", "cmpR", "foo", "foobar"]])
        XCTAssertEqual(PathCompletion.accept(typed: "/x/cmpL", subdirs: subs), "/x/cmpL/")
        XCTAssertEqual(PathCompletion.accept(typed: "/x/cmp", subdirs: subs), "/x/cmp", "ambiguous prefix stays")
        XCTAssertEqual(PathCompletion.accept(typed: "/x/foo", subdirs: subs), "/x/foo", "another folder starts with it")
        XCTAssertEqual(PathCompletion.accept(typed: "/x/cmpL/", subdirs: subs), "/x/cmpL/")
        XCTAssertEqual(PathCompletion.accept(typed: "relative/cmpL", subdirs: subs), "relative/cmpL")
    }

    func test_Ghost_NormalizesNFDFilesystemNames() {
        // The filesystem returns "Éclair" as NFD (E + combining acute U+0301); typed is NFC "É".
        let nfd = "E\u{0301}clair"
        let subs = lister(["/x": [nfd]])
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/x/É", subdirs: subs), "clair")
        // `accept` inserts the name as stored on disk (NFD): that path resolves on every volume.
        XCTAssertEqual(PathCompletion.accept(typed: "/x/É", subdirs: subs), "/x/\(nfd)/")
    }

    func test_Ghost_TrailingSlash_NoGhost() {
        // A trailing slash means "inside the folder": no ghost, even when the
        // last component is a prefix of a sibling ("Users" of "UsersBackup").
        let subs = lister(["/": ["Users", "UsersBackup"], "/Users": ["Downloads"]])
        XCTAssertEqual(PathCompletion.directoryGhost(forTyped: "/Users/", subdirs: subs), "")
    }

    func test_Accept_EmptyGhost_PreservesRawTyped() {
        // No match: the input comes back unchanged, without a silent NFC rewrite.
        let nfdTyped = "/x/E\u{0301}"   // NFD
        let subs = lister(["/x": ["Other"]])
        XCTAssertEqual(PathCompletion.accept(typed: nfdTyped, subdirs: subs), nfdTyped)
    }

    func test_Accept_EmitsRawOnDiskName() {
        let nfd = "Cafe\u{0301}"   // "Café" as NFD
        let subs = lister(["/x": [nfd]])
        XCTAssertEqual(PathCompletion.accept(typed: "/x/Caf", subdirs: subs), "/x/\(nfd)/")
    }

    func test_Accept_PrefixOfAnotherDir_NoSlash() {
        // "foo" is a folder and also a prefix of "foobar". Tab completes "/x/fo"
        // to "/x/foo" without "/", because the match is still ambiguous.
        let subs = lister(["/x": ["foo", "foobar"]])
        XCTAssertEqual(PathCompletion.accept(typed: "/x/fo", subdirs: subs), "/x/foo")
        // Typed further, the match is unique and gets the "/".
        XCTAssertEqual(PathCompletion.accept(typed: "/x/foob", subdirs: subs), "/x/foobar/")
    }

    func test_LongestCommonPrefix() {
        XCTAssertEqual(PathCompletion.longestCommonPrefix(["abcd", "abce", "abxy"]), "ab")
        XCTAssertEqual(PathCompletion.longestCommonPrefix(["solo"]), "solo")
        XCTAssertEqual(PathCompletion.longestCommonPrefix(["a", "b"]), "")
        XCTAssertEqual(PathCompletion.longestCommonPrefix([]), "")
    }

    /// The title-bar segments must not touch the file system. Appending a
    /// path component without a directory hint runs `lstat`, which froze the
    /// app at launch on an unresponsive network volume. So a path
    /// that does not exist yields folder URLs as well.
    func test_Segments_DoNotAskTheFileSystem() {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/a/b", isDirectory: true)
        let segments = PathBreadcrumb.segments(for: missing)
        XCTAssertEqual(segments.map(\.title).suffix(2), ["a", "b"])
        XCTAssertTrue(segments.allSatisfy(\.url.hasDirectoryPath), "\(segments.map(\.url))")
    }
}

/// How virtual `archive://` locations appear in the breadcrumb, the path editor,
/// the status bar and "Copy Current Path" (the display path), and the tab title.
/// Paths start with the archive file's path, never with a bare "/" or "/photos",
/// so it is clear that the panel is inside the archive. A tab is titled after
/// the archive at its root and after the folder inside it. An archive tab is
/// saved at the archive's folder.
@MainActor
final class ArchiveLocationDisplayTests: XCTestCase {
    private let archiveFile = URL(fileURLWithPath: "/Users/me/Projects/Team Offsite.zip")
    private var archiveRoot: URL!

    override func setUp() {
        // mount() needs no file on disk; the entry list only feeds listings.
        archiveRoot = ArchiveLocation.mount(fileURL: archiveFile, entries: [
            ArchiveEntry(path: "agenda.md", isDirectory: false, size: 12),
            ArchiveEntry(path: "photos/", isDirectory: true, size: nil),
            ArchiveEntry(path: "photos/2024/", isDirectory: true, size: nil),
            ArchiveEntry(path: "photos/2024/team.jpg", isDirectory: false, size: 3)
        ])
    }

    /// `archive://<id>/photos/` — built like the listing builds its folder items.
    private var photos: URL { archiveRoot.appendingPathComponent("photos", isDirectory: true) }
    private var photos2024: URL { photos.appendingPathComponent("2024", isDirectory: true) }

    // MARK: - Breadcrumb

    func test_Breadcrumb_ArchiveRoot_ContinuesRealPathWithArchiveFile() {
        let segments = PathBreadcrumb.segments(for: archiveRoot)
        XCTAssertEqual(segments.map(\.title), ["/", "Users", "me", "Projects", "Team Offsite.zip"])
        // The folder crumbs above the archive stay real folders (clicking one leaves the archive) …
        XCTAssertEqual(segments[3].url.path, "/Users/me/Projects")
        XCTAssertTrue(segments[3].url.isFileURL)
        // … and the archive crumb is the archive root itself.
        XCTAssertEqual(segments.last?.url, archiveRoot)
    }

    func test_Breadcrumb_InsideArchive_AppendsInternalPath() {
        let segments = PathBreadcrumb.segments(for: photos2024)
        XCTAssertEqual(segments.map(\.title),
                       ["/", "Users", "me", "Projects", "Team Offsite.zip", "photos", "2024"])
        XCTAssertEqual(segments[4].url, archiveRoot, "the archive crumb leads back to the archive root")
        XCTAssertEqual(segments[5].url, photos, "an internal crumb is the cumulative archive:// URL")
        XCTAssertEqual(segments[6].url, photos2024)
    }

    func test_Breadcrumb_ArchiveSegments_HaveUniqueIDs() {
        // The real root "/" and the archive root "archive://<id>/" share the path "/";
        // the crumb ids (SwiftUI ForEach) must not collide.
        let ids = PathBreadcrumb.segments(for: photos).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "duplicate crumb ids: \(ids)")
    }

    func test_Breadcrumb_LocalAndRemote_KeepTheirPattern() throws {
        XCTAssertEqual(PathBreadcrumb.segments(for: URL(fileURLWithPath: "/Users/me")).map(\.title),
                       ["/", "Users", "me"])
        let remote = try XCTUnwrap(URL(string: "sftp://alice@host.example/home/alice"))
        let segments = PathBreadcrumb.segments(for: remote)
        XCTAssertEqual(segments.map(\.title), ["alice@host.example", "home", "alice"])
        XCTAssertEqual(segments.first?.url, RemoteLocation.url(host: "alice@host.example", path: "/"))
    }

    // MARK: - Status bar, "Copy Current Path" and the path editor

    func test_DisplayPath_ArchiveRootAndSubfolder() {
        XCTAssertEqual(ArchiveLocation.displayPath(for: archiveRoot), "/Users/me/Projects/Team Offsite.zip")
        XCTAssertEqual(ArchiveLocation.displayPath(for: photos2024),
                       "/Users/me/Projects/Team Offsite.zip/photos/2024")
    }

    func test_DisplayPath_NonArchiveOrUnmounted_IsNil() throws {
        XCTAssertNil(ArchiveLocation.displayPath(for: URL(fileURLWithPath: "/Users/me")))
        let unmounted = try XCTUnwrap(URL(string: "archive://never-mounted/x"))
        XCTAssertNil(ArchiveLocation.displayPath(for: unmounted))
    }

    func test_EditablePath_InsideArchive_IsDisplayPath() {
        XCTAssertEqual(PathBreadcrumb.editablePath(for: photos), "/Users/me/Projects/Team Offsite.zip/photos")
        XCTAssertEqual(PathBreadcrumb.editablePath(for: URL(fileURLWithPath: "/Users/me")), "/Users/me")
    }

    // MARK: - Tab title and tab persistence

    func test_TabTitle_ArchiveRoot_IsArchiveName_SubfolderIsFolderName() {
        XCTAssertEqual(FilePanelTab(url: archiveRoot).title, "Team Offsite.zip")
        XCTAssertEqual(FilePanelTab(url: photos).title, "photos")
        XCTAssertEqual(FilePanelTab(url: URL(fileURLWithPath: "/Users/me/Projects")).title, "Projects")
    }

    func test_TabsPersistence_ArchiveTab_IsSavedAtArchiveFolder() throws {
        let suite = "ArchiveLocationDisplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = PanelTabsPersistence(defaults: defaults)
        let tabs = [FilePanelTab(url: URL(fileURLWithPath: "/Users/me")), FilePanelTab(url: photos)]
        store.persistTabs(activeTabID: tabs[1].id, tabs: tabs, key: "k")

        let restored = store.restoreTabs(for: "k", fallbackURL: URL(fileURLWithPath: "/"))
        XCTAssertEqual(restored.map(\.url.path), ["/Users/me", "/Users/me/Projects"],
                       "an archive tab is restored at the archive's folder, not dropped")
        XCTAssertEqual(restored.map(\.id), tabs.map(\.id))
        XCTAssertEqual(store.restoreActiveTabID(for: "k", tabs: restored), tabs[1].id)
    }

    func test_TabsPersistence_UnmountedArchiveTab_IsDropped() throws {
        let unmounted = try XCTUnwrap(URL(string: "archive://never-mounted/"))
        let tabs = [FilePanelTab(url: unmounted), FilePanelTab(url: URL(fileURLWithPath: "/x"))]
        XCTAssertEqual(PanelTabsPersistence.durableTabs(tabs).map(\.url.path), ["/x"])
    }
}

/// The path editor accepts the display path of an archive location: the archive file with
/// the folder inside it appended, as the status bar and "Copy Current Path" show it.
/// The result is the archive file with that folder as the URL fragment.
/// Whether the folder exists is checked when the archive opens (`PanelViewModel.enterArchive`).
@MainActor
final class ArchivePathEditorTests: XCTestCase {
    private var directory: URL!
    private var archive: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("archive-path-\(UUID().uuidString)")
        let source = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("photos"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source.appendingPathComponent("photos/group photo.jpg"))
        try Data("agenda".utf8).write(to: source.appendingPathComponent("agenda.md"))
        archive = directory.appendingPathComponent("Team Offsite.tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", archive.path, "-C", source.path, "."]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func fragment(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment
    }

    func test_ResolveTargetURL_FolderInsideArchive_IsTheArchiveFileWithTheFolderAsFragment() throws {
        let result = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path + "/photos"))
        XCTAssertEqual(result.path, archive.standardizedFileURL.path)
        XCTAssertEqual(fragment(of: result), "photos")
        // Deeper paths and names with spaces survive the round trip through the fragment.
        let deeper = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path + "/photos/group photo.jpg"))
        XCTAssertEqual(fragment(of: deeper), "photos/group photo.jpg")
        // Not checked here: the folder "nope" does not exist in the archive.
        XCTAssertEqual(fragment(of: try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path + "/nope"))), "nope")
    }

    func test_ResolveTargetURL_TheArchiveItself_HasNoFragment() throws {
        for typed in [archive.path, archive.path + "/"] {
            let result = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: typed), typed)
            XCTAssertEqual(result.path, archive.standardizedFileURL.path)
            XCTAssertNil(fragment(of: result))
        }
    }

    func test_ResolveTargetURL_SymbolicLinkToFolder_ResolvesToTheFolder() throws {
        // A listing of the link's own path fails, so the editor navigates to the target.
        let target = directory.appendingPathComponent("src", isDirectory: true)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let result = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: link.path))
        XCTAssertEqual(result.path, target.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    func test_ResolveTargetURL_PathBelowAnOrdinaryFile_StaysNil() {
        // A regular file resolves to itself; its folder opens with the cursor
        // on it. A path below a file resolves to nothing.
        let file = directory.appendingPathComponent("src/agenda.md")
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: file.path)?.standardizedFileURL.path,
                       file.standardizedFileURL.path)
        XCTAssertNil(PathBreadcrumb.resolveTargetURL(rawPath: file.path + "/inside"))
    }

    func test_ArchiveLocation_SplitsFragmentFromFile_AndIgnoresFoldersNamedLikeArchives() throws {
        let typed = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path + "/photos"))
        let location = try XCTUnwrap(AppViewModel.archiveLocation(typed))
        XCTAssertEqual(location.archive.standardizedFileURL.path, archive.standardizedFileURL.path)
        XCTAssertNil(fragment(of: location.archive))
        XCTAssertEqual(location.inside, "photos")
        XCTAssertEqual(AppViewModel.archiveLocation(archive)?.inside, "")
        // A folder named like an archive is a folder: the editor resolves it as before.
        let folder = directory.appendingPathComponent("not-an-archive.zip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(AppViewModel.archiveLocation(folder))
        XCTAssertEqual(PathBreadcrumb.resolveTargetURL(rawPath: folder.path)?.path, folder.standardizedFileURL.path)
        XCTAssertNil(AppViewModel.archiveLocation(URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString).zip")))
    }
}
