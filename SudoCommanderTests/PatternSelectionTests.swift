import XCTest
import AppKit
@testable import SudoCommander

/// Marking by pattern (+ / - / * / ⌥+).
@MainActor
final class PatternSelectionTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PatternSelectionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        for name in ["a.pdf", "b.PDF", "c.txt", "README"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ name: String, directory: Bool = false, parent: Bool = false) -> FileItem {
        FileItem(id: name, url: URL(fileURLWithPath: "/tmp/\(name)"), name: name, displayName: name,
                 kind: parent ? .parent : (directory ? .directory : .regularFile),
                 size: nil, modificationDate: nil, typeDescription: "", isHidden: false,
                 isDirectoryLike: directory || parent)
    }

    // MARK: - Pure matching

    func test_Wildcard_StarQuestionMarkAndCase() {
        XCTAssertTrue(PatternSelection.wildcard("Report.PDF", "*.pdf"))
        XCTAssertTrue(PatternSelection.wildcard("img_0042.jpg", "img_????.jpg"))
        XCTAssertFalse(PatternSelection.wildcard("img_42.jpg", "img_????.jpg"))
        XCTAssertTrue(PatternSelection.wildcard("a.tar.gz", "*.gz"))
        XCTAssertTrue(PatternSelection.wildcard("anything", "*"))
        XCTAssertFalse(PatternSelection.wildcard("notes.txt", "*.pdf"))
        XCTAssertTrue(PatternSelection.wildcard("abcabc", "*abc"))
    }

    func test_Patterns_SplitOnSemicolonAndTrim() {
        XCTAssertEqual(PatternSelection.patterns(from: " *.jpg ; *.png;; "), ["*.jpg", "*.png"])
        XCTAssertEqual(PatternSelection.patterns(from: "  "), [])
    }

    func test_Matches_FilesFoldersAndParent() {
        let pdf = item("x.pdf"), bare = item("README"), folder = item("docs", directory: true)
        XCTAssertTrue(PatternSelection.matches(pdf, patterns: ["*.*"]))
        XCTAssertTrue(PatternSelection.matches(bare, patterns: ["*.*"]), "*.* includes files without extension")
        XCTAssertFalse(PatternSelection.matches(folder, patterns: ["*"]), "plain patterns match files only")
        XCTAssertTrue(PatternSelection.matches(folder, patterns: ["*/"]))
        XCTAssertTrue(PatternSelection.matches(folder, patterns: ["do*/"]))
        XCTAssertFalse(PatternSelection.matches(pdf, patterns: ["*/"]))
        XCTAssertFalse(PatternSelection.matches(item("..", parent: true), patterns: ["*", "*/"]))
    }

    func test_DefaultAndSameExtensionPattern() {
        XCTAssertEqual(PatternSelection.defaultPattern(cursor: item("scan.PDF")), "*.PDF")
        XCTAssertEqual(PatternSelection.defaultPattern(cursor: item("README")), "*.*")
        XCTAssertEqual(PatternSelection.defaultPattern(cursor: item("docs", directory: true)), "*.*")
        XCTAssertEqual(PatternSelection.defaultPattern(cursor: nil), "*.*")
        XCTAssertNil(PatternSelection.sameExtensionPattern(cursor: item("..", parent: true)))
    }

    // MARK: - Keys

    func test_MarkingKeys_ByCharacter() {
        XCTAssertEqual(KeyCatcherView.markingKey(char: "+", modifiers: []), .markPattern)
        XCTAssertEqual(KeyCatcherView.markingKey(char: "+", modifiers: .shift), .markPattern, "US layout: ⇧=")
        XCTAssertEqual(KeyCatcherView.markingKey(char: "+", modifiers: .option), .markSameExtension)
        XCTAssertEqual(KeyCatcherView.markingKey(char: "-", modifiers: []), .unmarkPattern)
        XCTAssertEqual(KeyCatcherView.markingKey(char: "*", modifiers: .shift), .invertMarks)
        XCTAssertNil(KeyCatcherView.markingKey(char: "+", modifiers: .command), "⌘+ stays the viewer zoom")
        XCTAssertNil(KeyCatcherView.markingKey(char: "-", modifiers: .control))
        XCTAssertNil(KeyCatcherView.markingKey(char: "a", modifiers: []))
    }

    // MARK: - App flow

    private func loadedApp() async throws -> AppViewModel {
        let suite = "PatternSelectionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        left.reload()
        for _ in 0..<400 where !left.items.contains(where: { $0.name == "README" }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(left.items.contains { $0.name == "README" }, "Listing did not load")
        return app
    }

    private func markedNames(_ panel: PanelViewModel) -> Set<String> {
        Set(panel.items.filter { panel.selection.contains($0.id) }.map(\.name))
    }

    func test_ApplyPattern_SelectsAddsAndDeselects() async throws {
        let app = try await loadedApp()
        let panel = app.left
        app.applyPattern("*.pdf", select: true, to: panel)
        XCTAssertEqual(markedNames(panel), ["a.pdf", "b.PDF"])
        app.applyPattern("*.txt; docs/", select: true, to: panel)
        XCTAssertEqual(markedNames(panel), ["a.pdf", "b.PDF", "c.txt", "docs"], "+ adds to existing marks")
        app.applyPattern("*.PDF", select: false, to: panel)
        XCTAssertEqual(markedNames(panel), ["c.txt", "docs"])
        XCTAssertEqual(app.statusMessage, String(localized: "\(2) items selected"))
    }

    func test_ApplyPattern_NoMatch_KeepsMarksAndReports() async throws {
        let app = try await loadedApp()
        app.applyPattern("*.pdf", select: true, to: app.left)
        app.applyPattern("*.xyz", select: true, to: app.left)
        XCTAssertEqual(markedNames(app.left), ["a.pdf", "b.PDF"])
        XCTAssertEqual(app.statusMessage, String(localized: "No items match “\("*.xyz")”"))
    }

    func test_InvertMarks_FilesOnly_FoldersUntouched() async throws {
        let app = try await loadedApp()
        app.applyPattern("*.pdf", select: true, to: app.left)
        app.invertMarks()
        XCTAssertEqual(markedNames(app.left), ["c.txt", "README"], "folders must not get marked")
        XCTAssertFalse(app.left.items.contains { $0.isParentEntry && app.left.selection.contains($0.id) })

        // An explicitly marked folder keeps its mark.
        app.applyPattern("docs/", select: true, to: app.left)
        app.invertMarks()
        XCTAssertEqual(markedNames(app.left), ["a.pdf", "b.PDF", "docs"])
    }

    func test_MarkSameExtension_UsesCursorFile() async throws {
        let app = try await loadedApp()
        let panel = app.left
        let pdf = try XCTUnwrap(panel.items.first { $0.name == "a.pdf" })
        panel.setCursor(pdf.id)
        app.markSameExtension()
        XCTAssertEqual(markedNames(panel), ["a.pdf", "b.PDF"])

        let folder = try XCTUnwrap(panel.items.first { $0.name == "docs" })
        panel.setCursor(folder.id)
        app.markSameExtension()
        XCTAssertEqual(app.statusMessage, String(localized: "No file with an extension under the cursor"))
    }
}
