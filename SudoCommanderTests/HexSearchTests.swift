import XCTest
@testable import SudoCommander

/// Search in the hex inspector: hex bytes and text in several encodings.
final class HexSearchTests: XCTestCase {

    func test_SparseSliceAgreesWithMaterializedBytesAcrossEncodingsAndLimits() throws {
        let utf16 = try XCTUnwrap("MiXeD中".data(using: .utf16LittleEndian))
        var bytes = Data([0xEE, 0xEF])
        for index in 0..<16 {
            bytes.append(contentsOf: "ab!".utf8)
            bytes.append(utf16)
            bytes.append(UInt8(index))
        }
        let slice = bytes.dropFirst(2)
        XCTAssertEqual(slice.startIndex, 2)
        var edits: [Int: UInt8] = [:]
        var expected = Data(slice)
        for index in stride(from: 1, to: expected.count, by: 19) {
            expected[index] ^= 0x20
            edits[index] = expected[index]
        }
        let source = HexSearch.Source(base: slice, edits: edits)
        for (query, mode): (String, HexSearch.Interpretation) in [
            ("0x616221", .auto), ("mixed中", .text), ("AB!", .text), ("", .text)
        ] {
            for limit in [0, 1, 5, 100] {
                XCTAssertEqual(source.matches(query: query, interpretation: mode, limit: limit),
                               HexSearch.matches(in: expected, query: query, interpretation: mode, limit: limit))
            }
        }
    }

    func test_CancelledInspectorSearchReturnsNoHitsEvenWithAnImmediateMatch() async {
        let child = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await FileInspectorView.searchMatches(in: Data([0x41]), edits: [0: 0x42], query: "42", handedOver: nil)
        }
        let matches = await child.value
        XCTAssertTrue(matches.isEmpty)
    }

    func test_ActiveSearchChecksCancellationAcrossCandidateComparisons() async {
        let child = Task {
            // One early match, followed by overlapping incomplete candidates in a small fixture.
            let sample = String(repeating: "a", count: 32)
            let contents = Data((sample + "b " + String(repeating: sample, count: 512)).utf8)
            let source = HexSearch.Source(base: contents, edits: [contents.count - 1: 0x41])
            var checks = 0
            let results = source.matches(query: sample + "b", interpretation: .text) {
                checks += 1
                if checks == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return Task.isCancelled
            }
            return (checks, results.count)
        }
        let (checks, count) = await child.value
        XCTAssertGreaterThanOrEqual(checks, 2, "the scan must poll even without many candidate starts")
        XCTAssertEqual(count, 0, "a cancelled scan must not publish its earlier partial hits")
    }

    func test_HexBytes_Parsing() {
        XCTAssertEqual(HexSearch.hexBytes("4D 5A"), [0x4D, 0x5A])
        XCTAssertEqual(HexSearch.hexBytes("0x4d5a90"), [0x4D, 0x5A, 0x90])
        XCTAssertEqual(HexSearch.hexBytes("ff"), [0xFF])
        XCTAssertNil(HexSearch.hexBytes("CAFE"), "a word stays text")
        XCTAssertNil(HexSearch.hexBytes("4D 5"), "odd group")
        XCTAssertNil(HexSearch.hexBytes("0x4D5"), "odd digit count")
        XCTAssertNil(HexSearch.hexBytes("zz yy"))
        XCTAssertNil(HexSearch.hexBytes(""))
    }

    func test_Matches_HexBytes_Exact() {
        let data = Data([0x00, 0x4D, 0x5A, 0x90, 0x4D, 0x5A, 0x6D, 0x7A])
        XCTAssertEqual(HexSearch.matches(in: data, query: "4D 5A"),
                       [.init(offset: 1, length: 2), .init(offset: 4, length: 2)])
        XCTAssertTrue(HexSearch.matches(in: data, query: "6D 5A").isEmpty)
    }

    func test_Matches_Text_EncodingsAndCase() {
        var bytes = [UInt8]("xx Invoice yy".utf8)
        bytes += [0x00, 0x01]
        bytes += [UInt8]("INVOICE".data(using: .utf16LittleEndian)!)
        bytes += [UInt8]("Café".data(using: .windowsCP1252)!)
        let data = Data(bytes)
        let hits = HexSearch.matches(in: data, query: "invoice")
        XCTAssertEqual(hits.count, 2, "UTF-8 and UTF-16LE")
        XCTAssertEqual(hits.first, .init(offset: 3, length: 7))
        XCTAssertEqual(hits.last?.length, 14, "UTF-16 has two bytes per letter")
        XCTAssertEqual(HexSearch.matches(in: data, query: "café").count, 1, "Windows-1252")
        XCTAssertTrue(HexSearch.matches(in: data, query: "").isEmpty)
    }

    /// A term from the panel's content search is text: "be" was searched as the
    /// byte 0xBE and not found in "to be".
    func test_Matches_TextInterpretation_SearchesAHexPairAsText() {
        let data = Data("to be".utf8)
        XCTAssertTrue(HexSearch.matches(in: data, query: "be").isEmpty, "typed, a single hex pair stays a byte")
        XCTAssertEqual(HexSearch.matches(in: data, query: "be", interpretation: .text), [.init(offset: 3, length: 2)])
    }

    func test_Matches_RespectsLimit() {
        let data = Data(repeating: 0x41, count: 100)
        XCTAssertEqual(HexSearch.matches(in: data, query: "41", limit: 5).count, 5)
        XCTAssertEqual(HexSearch.matches(in: data, query: "a").count, 100, "text search folds case")
    }

    func test_Matches_UTF16NonASCII_DoesNotFalseMatchASCII() {
        let data = Data("flag -n and n- option".utf8)
        XCTAssertTrue(HexSearch.matches(in: data, query: "中").isEmpty)
        let utf16 = "中".data(using: .utf16LittleEndian)!
        XCTAssertEqual(HexSearch.matches(in: utf16, query: "中"), [.init(offset: 0, length: 2)])
    }
}
