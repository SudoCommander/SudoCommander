import XCTest
@testable import SudoCommander

/// Pins the raw values that UserDefaults stores for `PanelSortKey`. Changing
/// one resets the saved sort order of existing users.
final class PanelSortKeyTests: XCTestCase {

    func test_RawValuesAreStable() {
        XCTAssertEqual(PanelSortKey.name.rawValue, "name")
        XCTAssertEqual(PanelSortKey.size.rawValue, "size")
        XCTAssertEqual(PanelSortKey.modificationDate.rawValue, "modificationDate")
        XCTAssertEqual(PanelSortKey.fileType.rawValue, "fileType")
    }

    func test_CodableRoundTrip() throws {
        for sortKey in [PanelSortKey.name, .size, .modificationDate, .fileType] {
            let data = try JSONEncoder().encode(sortKey)
            let decoded = try JSONDecoder().decode(PanelSortKey.self, from: data)
            XCTAssertEqual(decoded, sortKey)
        }
    }

    func test_DecodingFromKnownJSON() throws {
        let json = Data(#""fileType""#.utf8)
        let decoded = try JSONDecoder().decode(PanelSortKey.self, from: json)
        XCTAssertEqual(decoded, .fileType)
    }
}
