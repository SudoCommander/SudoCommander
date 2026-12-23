import XCTest
@testable import SudoCommander

/// "Find text" in the panel: the `text:` token filters the listing by file content,
/// flat and recursive, combined with the other search criteria.
@MainActor
final class FindTextPanelTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FindText-\(UUID().uuidString)")
        let sub = root.appendingPathComponent("Subfolder")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contract-Folder"),
                                                withIntermediateDirectories: true)
        try "Subcontract for the renovation".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "Shopping list".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE] + [UInt8]("Employment contract".data(using: .utf16LittleEndian)!))
            .write(to: root.appendingPathComponent("c.log"))
        try "Contract in the subfolder".write(to: sub.appendingPathComponent("d.md"), atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func panel(subfolders: Bool, defaults existing: UserDefaults? = nil) async throws -> PanelViewModel {
        let suite = "FindText-\(UUID().uuidString)"
        let defaults = existing ?? UserDefaults(suiteName: suite)!
        if existing == nil { addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) } }
        let panel = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                   persistence: PanelTabsPersistence(defaults: defaults))
        panel.setSearchIncludesSubfolders(subfolders)
        panel.reload()
        try await waitUntil { panel.items.contains { $0.name == "a.txt" } }
        return panel
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    private func names(_ panel: PanelViewModel) -> Set<String> {
        Set(panel.items.filter { !$0.isParentEntry }.map(\.name))
    }

    /// Waits until no content scan and no recursive search runs. A second check
    /// after 100 ms catches work that starts only after the first idle moment.
    private func settle(_ panel: PanelViewModel) async throws {
        try await waitUntil { panel.contentScanRemaining == 0 && !panel.isSearchingRecursively }
        try await Task.sleep(nanoseconds: 100_000_000)
        try await waitUntil { panel.contentScanRemaining == 0 && !panel.isSearchingRecursively }
    }

    func test_Flat_FiltersByContent_FoldersNeverMatch() async throws {
        let panel = try await panel(subfolders: false)
        panel.searchQuery = "text:contract"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt", "c.log"], "UTF-8 and UTF-16 hits; folder names don't count")
        XCTAssertTrue(panel.items.contains { $0.isParentEntry }, "'..' stays")

        panel.searchQuery = ""
        XCTAssertTrue(names(panel).isSuperset(of: ["a.txt", "b.txt", "c.log", "Contract-Folder", "Subfolder"]))
        XCTAssertEqual(panel.contentScanRemaining, 0)
    }

    func test_Recursive_FindsFilesInSubfolders() async throws {
        let panel = try await panel(subfolders: true)
        panel.searchQuery = "text:\"contract\""
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt", "c.log", "d.md"])
    }

    /// The recursive lister stops at `maxSearchResults` items. A content search must
    /// not apply that cap to its candidates: in a tree with more files than the cap,
    /// the files listed late were never read, and the panel showed "0+ matches".
    /// The cap counts matches instead.
    func test_Recursive_ContentSearch_LooksPastTheListCap() async throws {
        let saved = DirectoryLister.maxSearchResults
        DirectoryLister.maxSearchResults = 4
        addTeardownBlock { DirectoryLister.maxSearchResults = saved }
        let filler = root.appendingPathComponent("Filler")
        try FileManager.default.createDirectory(at: filler, withIntermediateDirectories: true)
        for index in 0..<20 {
            try "nothing to see".write(to: filler.appendingPathComponent("f\(index).txt"), atomically: true, encoding: .utf8)
        }
        let panel = try await panel(subfolders: true)
        panel.searchQuery = "text:contract"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt", "c.log", "d.md"])
        XCTAssertFalse(panel.searchResultsCapped, "three matches stay below the cap of four")
    }

    func test_CombinedWithNameFilter() async throws {
        let panel = try await panel(subfolders: true)
        panel.searchQuery = "text:contract *.txt"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt"])
    }

    func test_ChangingText_RescansWithNewText() async throws {
        let panel = try await panel(subfolders: false)
        panel.searchQuery = "text:contract"
        try await settle(panel)
        panel.searchQuery = "text:shop"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["b.txt"])
    }

    /// A symbolic link to a listed matching file is no second hit, flat or
    /// recursive. A link whose target lies outside the searched
    /// folder stays a hit.
    func test_LinkToListedFile_IsNoSecondHit() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("FindText-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        try "Contract outside".write(to: outside.appendingPathComponent("out.txt"), atomically: true, encoding: .utf8)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: root.appendingPathComponent("link-a.txt"),
                                       withDestinationURL: root.appendingPathComponent("a.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("Subfolder/link-up.txt"),
                                       withDestinationURL: root.appendingPathComponent("a.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("link-out.txt"),
                                       withDestinationURL: outside.appendingPathComponent("out.txt"))

        let flat = try await panel(subfolders: false)
        flat.searchQuery = "text:contract"
        try await settle(flat)
        XCTAssertEqual(names(flat), ["a.txt", "c.log", "link-out.txt"])

        let recursive = try await panel(subfolders: true)
        recursive.searchQuery = "text:contract"
        try await settle(recursive)
        XCTAssertEqual(names(recursive), ["a.txt", "c.log", "d.md", "link-out.txt"])
    }

    // MARK: - Query building and parsing

    func test_ParserReadsTextToken() {
        let filter = SearchQueryParser.parse("text:\"foo bar\" ext:pdf")
        XCTAssertEqual(filter.contentText, "foo bar")
        XCTAssertEqual(filter.extensions, ["pdf"])
        XCTAssertEqual(filter.kind, "files", "content search implies files")
        XCTAssertTrue(filter.hasAnyCriterion)
        XCTAssertEqual(SearchQueryParser.parse("TEXT:Invoice").contentText, "Invoice")
        XCTAssertEqual(SearchQueryParser.parse("Invoice").contentText, "")
    }

    // MARK: - Search mode "Content"

    func test_EffectiveQuery_ContentModeKeepsFilters() {
        XCTAssertEqual(PanelViewModel.effectiveQuery(" Invoice 2026 ", content: false), "Invoice 2026")
        XCTAssertEqual(PanelViewModel.effectiveQuery("Invoice 2026", content: true), "text:\"Invoice 2026\"")
        let mixed = PanelViewModel.effectiveQuery("Invoice *.pdf >1MB 2026", content: true)
        XCTAssertEqual(mixed, "*.pdf >1MB text:\"Invoice 2026\"")
        let filter = SearchQueryParser.parse(mixed)
        XCTAssertEqual(filter.contentText, "Invoice 2026")
        XCTAssertEqual(filter.extensions, ["pdf"])
        XCTAssertEqual(PanelViewModel.effectiveQuery("*.txt", content: true), "*.txt", "filters only: no text term")
        XCTAssertEqual(PanelViewModel.effectiveQuery("", content: true), "")
        XCTAssertEqual(PanelViewModel.effectiveQuery("<div>", content: true), "text:\"<div>\"")
        XCTAssertEqual(PanelViewModel.effectiveQuery("<= >= <T>", content: true), "text:\"<= >= <T>\"")
        XCTAssertEqual(PanelViewModel.effectiveQuery("<div> >5MB *.tar.gz", content: true), ">5MB text:\"<div> *.tar.gz\"")
        XCTAssertEqual(PanelViewModel.effectiveQuery("<2026-01-01 error", content: true), "<2026-01-01 text:\"error\"")
    }

    func test_ContentMode_SearchesTypedWordsInContents() async throws {
        let panel = try await panel(subfolders: false)
        panel.searchInContent = true
        panel.searchQuery = "contract"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt", "c.log"])

        panel.searchQuery = "contract *.txt"
        try await settle(panel)
        XCTAssertEqual(names(panel), ["a.txt"])

        panel.searchInContent = false      // back to names: "contract" matches the folder name
        try await settle(panel)
        XCTAssertEqual(names(panel), [], "*.txt + name 'contract' → nothing")
        panel.searchQuery = "contract"
        XCTAssertEqual(names(panel), ["Contract-Folder"])
    }

    func test_ContentMode_IsPersistedPerPanel() async throws {
        let suite = "FindText-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let first = try await panel(subfolders: false, defaults: defaults)
        XCTAssertFalse(first.searchInContent)
        first.searchInContent = true
        let second = try await panel(subfolders: false, defaults: defaults)
        XCTAssertTrue(second.searchInContent)
    }

    func test_ExactNameAndExtension_DoNotOfferAnEmptyContentSearch() async throws {
        let panel = try await panel(subfolders: false)
        for query in ["name:Missing.md kind:file", "*.docx kind:file"] {
            panel.searchQuery = query
            XCTAssertFalse(panel.suggestsContentSearch, query)
        }
        let mixed = PanelViewModel.effectiveQuery(#"name:"Quarter One.md" note"#, content: true)
        XCTAssertEqual(SearchQueryParser.parse(mixed).exactName, "Quarter One.md")
        XCTAssertEqual(SearchQueryParser.parse(mixed).contentText, "note")
    }

    func test_SuggestsContentSearch_OnlyForEmptyNameSearch() async throws {
        let panel = try await panel(subfolders: false)
        XCTAssertFalse(panel.suggestsContentSearch, "no search")
        panel.searchQuery = "Subcontract"          // only in the content of a.txt
        XCTAssertTrue(panel.suggestsContentSearch)
        panel.searchQuery = "a.txt"
        XCTAssertFalse(panel.suggestsContentSearch, "name hits exist")
        panel.searchQuery = "Subcontract"
        panel.searchInContent = true
        try await settle(panel)
        XCTAssertFalse(panel.suggestsContentSearch, "already searching contents")
        XCTAssertEqual(names(panel), ["a.txt"])
    }
}
