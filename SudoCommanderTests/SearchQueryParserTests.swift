import XCTest
@testable import SudoCommander

final class SearchQueryParserTests: XCTestCase {

    // MARK: - Substring

    func test_ExactName_UsesTheWholeFilenameAndRetainsOtherFilters() {
        let terms = #"name:"Quarter One.md" kind:file"#
        let filter = SearchQueryParser.parse(terms)
        let items = ["Quarter One.md", "old Quarter One.md", "QUARTER ONE.MD", "Quarter One.md.bak"].map { makeItem(name: $0) }
        XCTAssertTrue(filter.hasAnyCriterion)
        XCTAssertEqual(filter.exactName, "Quarter One.md")
        XCTAssertTrue(filter.contentText.isEmpty)
        XCTAssertEqual(NaturalLanguageSearch.apply(filter, to: items).map(\.name), ["Quarter One.md", "QUARTER ONE.MD"])
        XCTAssertTrue(NaturalLanguageSearch.apply(SearchQueryParser.parse(terms + " *.txt"), to: items).isEmpty)
        XCTAssertEqual(NaturalLanguageSearch.apply(SearchQueryParser.parse("One.md"), to: items).count, 4)
        XCTAssertFalse(SearchQueryParser.parse("name:README.md").summary.hasSuffix(" · "))
    }

    func test_BareSubstring() {
        let f = SearchQueryParser.parse("Inventory")
        XCTAssertEqual(f.nameContains, "Inventory")
        XCTAssertTrue(f.extensions.isEmpty)
        XCTAssertEqual(f.kind, "any")
        XCTAssertEqual(f.minSizeBytes, 0)
        XCTAssertEqual(f.maxSizeBytes, 0)
    }

    func test_WildcardsAreStripped() {
        XCTAssertEqual(SearchQueryParser.parse("*foo*").nameContains, "foo")
        XCTAssertEqual(SearchQueryParser.parse("*foo").nameContains, "foo")
        XCTAssertEqual(SearchQueryParser.parse("foo*").nameContains, "foo")
    }

    func test_QuotedMultiWordSubstring() {
        let f = SearchQueryParser.parse("\"foo bar\"")
        XCTAssertEqual(f.nameContains, "foo bar")
    }

    func test_MultipleTokensJoinedWithSpace() {
        let f = SearchQueryParser.parse("Inventory Appendix")
        XCTAssertEqual(f.nameContains, "Inventory Appendix")
    }

    // MARK: - namePhrases (phrase-preserving)

    /// A quoted multi-word substring stays one phrase in `namePhrases`, so
    /// `apply()` matches it as a whole, not word by word.
    func test_NamePhrases_QuotedPhrase_IsSinglePhrase() {
        let f = SearchQueryParser.parse("\"Invoice 2024\"")
        XCTAssertEqual(f.namePhrases, ["Invoice 2024"])
        XCTAssertEqual(f.nameContains, "Invoice 2024")  // Joined form stays
    }

    func test_NamePhrases_UnquotedMultiWord_IsTwoPhrases() {
        let f = SearchQueryParser.parse("Inventory Appendix")
        XCTAssertEqual(f.namePhrases, ["Inventory", "Appendix"])
        XCTAssertEqual(f.nameContains, "Inventory Appendix")
    }

    func test_NamePhrases_MixedQuotedAndPlain() {
        let f = SearchQueryParser.parse("\"foo bar\" baz")
        XCTAssertEqual(f.namePhrases, ["foo bar", "baz"])
    }

    func test_NamePhrases_SingleWord() {
        let f = SearchQueryParser.parse("Inventory")
        XCTAssertEqual(f.namePhrases, ["Inventory"])
    }

    /// `apply()` matches a quoted phrase literally: only names that contain the
    /// whole phrase match.
    func test_Apply_QuotedPhrase_RespectsPhraseSemantics() {
        let filter = SearchQueryParser.parse("\"Invoice 2024\"")
        let items: [FileItem] = [
            makeItem(name: "Invoice 2024.pdf"),
            makeItem(name: "Invoice_2024.pdf"),  // phrase not contained → no match
            makeItem(name: "Invoice_March_2024.pdf"),  // phrase not contained → no match
        ]
        let filtered = NaturalLanguageSearch.apply(filter, to: items)
        XCTAssertEqual(filtered.map(\.name), ["Invoice 2024.pdf"])
    }

    /// Unquoted words match anywhere in the name, but every word must occur.
    func test_Apply_UnquotedMultiToken_AndMatches() {
        let filter = SearchQueryParser.parse("Invoice 2024")
        let items: [FileItem] = [
            makeItem(name: "Invoice 2024.pdf"),
            makeItem(name: "Invoice_2024.pdf"),          // both contain → match
            makeItem(name: "Invoice_March_2024.pdf"),    // both contain → match
            makeItem(name: "Invoice_March.pdf"),         // 2024 missing → no match
        ]
        let filtered = NaturalLanguageSearch.apply(filter, to: items)
        XCTAssertEqual(filtered.map(\.name).sorted(),
                       ["Invoice 2024.pdf", "Invoice_2024.pdf", "Invoice_March_2024.pdf"])
    }

    // MARK: - Test helper

    private func makeItem(name: String) -> FileItem {
        FileItem(
            id: "/tmp/\(name)",
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            name: name,
            displayName: name,
            kind: .regularFile,
            size: 100,
            modificationDate: nil,
            typeDescription: "",
            isHidden: false,
            isDirectoryLike: false
        )
    }

    // MARK: - Extensions

    func test_DotExtensionShortForm() {
        let f = SearchQueryParser.parse("*.pdf")
        XCTAssertEqual(f.extensions, ["pdf"])
        XCTAssertEqual(f.nameContains, "")
    }

    func test_ExtColon_SingleExtension() {
        let f = SearchQueryParser.parse("ext:pdf")
        XCTAssertEqual(f.extensions, ["pdf"])
    }

    func test_ExtColon_MultipleExtensions() {
        let f = SearchQueryParser.parse("ext:pdf,docx,xls")
        XCTAssertEqual(f.extensions, ["pdf", "docx", "xls"])
    }

    func test_ExtColon_StripsLeadingDot() {
        let f = SearchQueryParser.parse("ext:.pdf,.docx")
        XCTAssertEqual(f.extensions, ["pdf", "docx"])
    }

    // MARK: - Size

    func test_SizeGreaterThan_MB() {
        let f = SearchQueryParser.parse(">5MB")
        XCTAssertEqual(f.minSizeBytes, 5 * 1024 * 1024)
        XCTAssertEqual(f.maxSizeBytes, 0)
    }

    func test_SizeLessThan_KB() {
        let f = SearchQueryParser.parse("<100KB")
        XCTAssertEqual(f.maxSizeBytes, 100 * 1024)
        XCTAssertEqual(f.minSizeBytes, 0)
    }

    func test_Size_GB() {
        XCTAssertEqual(SearchQueryParser.parse(">1GB").minSizeBytes, 1_073_741_824)
    }

    func test_Size_Bytes_WithoutSuffix() {
        XCTAssertEqual(SearchQueryParser.parse(">512").minSizeBytes, 512)
    }

    // MARK: - Date

    func test_DateGreaterThan() {
        let f = SearchQueryParser.parse(">2026-01-01")
        XCTAssertEqual(f.modifiedAfter, "2026-01-01")
        XCTAssertEqual(f.modifiedBefore, "")
    }

    func test_DateLessThan() {
        let f = SearchQueryParser.parse("<2026-12-31")
        XCTAssertEqual(f.modifiedBefore, "2026-12-31")
        XCTAssertEqual(f.modifiedAfter, "")
    }

    // MARK: - Kind

    func test_KindFolder() {
        XCTAssertEqual(SearchQueryParser.parse("kind:folder").kind, "folders")
        XCTAssertEqual(SearchQueryParser.parse("kind:folders").kind, "folders")
        XCTAssertEqual(SearchQueryParser.parse("kind:dir").kind, "folders")
    }

    func test_KindFile() {
        XCTAssertEqual(SearchQueryParser.parse("kind:file").kind, "files")
        XCTAssertEqual(SearchQueryParser.parse("kind:files").kind, "files")
    }

    func test_KindUnknown_FallsBackToAny() {
        XCTAssertEqual(SearchQueryParser.parse("kind:weird").kind, "any")
    }

    // MARK: - Combined

    func test_NameAndExtension() {
        let f = SearchQueryParser.parse("Inventory ext:pdf")
        XCTAssertEqual(f.nameContains, "Inventory")
        XCTAssertEqual(f.extensions, ["pdf"])
    }

    func test_FullCombination() {
        let f = SearchQueryParser.parse("Inventory *.pdf >5MB <100MB >2026-01-01 kind:file")
        XCTAssertEqual(f.nameContains, "Inventory")
        XCTAssertEqual(f.extensions, ["pdf"])
        XCTAssertEqual(f.minSizeBytes, 5 * 1024 * 1024)
        XCTAssertEqual(f.maxSizeBytes, 100 * 1024 * 1024)
        XCTAssertEqual(f.modifiedAfter, "2026-01-01")
        XCTAssertEqual(f.kind, "files")
    }

    // MARK: - Edge cases

    func test_EmptyInput_NoFilter() {
        let f = SearchQueryParser.parse("")
        XCTAssertFalse(f.hasAnyCriterion)
    }

    func test_WhitespaceOnly_NoFilter() {
        let f = SearchQueryParser.parse("   \t  ")
        XCTAssertFalse(f.hasAnyCriterion)
    }

    func test_UnknownOperator_FallsBackToSubstring() {
        // `>foo` is neither a date nor a size → becomes the substring "foo"
        XCTAssertEqual(SearchQueryParser.parse(">foo").nameContains, "foo")
    }

    func test_DuplicateExtensions_Deduplicated() {
        let f = SearchQueryParser.parse("ext:pdf,pdf,docx,pdf")
        XCTAssertEqual(f.extensions, ["pdf", "docx"])
    }

    func test_Summary_GeneratedFromFilter() {
        let f = SearchQueryParser.parse("Inventory ext:pdf >5MB")
        XCTAssertTrue(f.summary.contains("Inventory"))
        XCTAssertTrue(f.summary.contains("pdf"))
        XCTAssertTrue(f.summary.contains("MB"))
    }

    func test_ParseSize_InfinityAndOverflow_ReturnNilWithoutCrashing() {
        for raw in ["infb", "infmb", "nanb", "10000000tb", "1e20b", "99999999999999999999b"] {
            XCTAssertNil(SearchQueryParser.parseSize(raw), raw)
            _ = SearchQueryParser.parse(">\(raw)")
            _ = SearchQueryParser.parse("<\(raw)")
        }
    }
}
