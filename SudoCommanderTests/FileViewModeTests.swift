import XCTest
@testable import SudoCommander

/// Tests for the view mode (Standard/List/Tile) and its persistence.
final class FileViewModeTests: XCTestCase {

    func test_AllCases_AreExactlyThree() {
        XCTAssertEqual(FileViewMode.allCases.count, 3)
        XCTAssertEqual(FileViewMode.allCases, [.standard, .list, .grid])
    }

    func test_RawValue_RoundTrips() {
        for mode in FileViewMode.allCases {
            XCTAssertEqual(FileViewMode(rawValue: mode.rawValue), mode)
        }
    }

    func test_RawValues_AreStable() {
        // Stable strings — they land in UserDefaults and must not
        // change, otherwise the remembered mode is lost on an update.
        XCTAssertEqual(FileViewMode.standard.rawValue, "standard")
        XCTAssertEqual(FileViewMode.list.rawValue, "list")
        XCTAssertEqual(FileViewMode.grid.rawValue, "grid")
    }

    func test_SymbolNamesAndHelp_AreNonEmpty() {
        for mode in FileViewMode.allCases {
            XCTAssertFalse(mode.symbolName.isEmpty)
            XCTAssertFalse(mode.help.isEmpty)
        }
    }

    func test_UnknownRawValue_IsNil() {
        XCTAssertNil(FileViewMode(rawValue: "columns"))
        XCTAssertNil(FileViewMode(rawValue: ""))
    }
}

/// Tests for the global `viewMode` persistence in `AppViewModel`.
@MainActor
final class AppViewModelViewModeTests: XCTestCase {

    private let key = "SudoCommander.ViewMode"
    private var savedValue: String?

    override func setUp() {
        super.setUp()
        savedValue = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        if let savedValue {
            UserDefaults.standard.set(savedValue, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func test_DefaultViewMode_IsStandard_WhenNothingPersisted() {
        let app = AppViewModel()
        XCTAssertEqual(app.viewMode, .standard)
    }

    func test_SettingViewMode_PersistsRawValue() {
        let app = AppViewModel()
        app.viewMode = .grid
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "grid")
        app.viewMode = .list
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "list")
    }

    func test_ViewMode_RestoredFromUserDefaults() {
        UserDefaults.standard.set("grid", forKey: key)
        let app = AppViewModel()
        XCTAssertEqual(app.viewMode, .grid)
    }

    func test_InvalidPersistedValue_FallsBackToStandard() {
        UserDefaults.standard.set("nonsense", forKey: key)
        let app = AppViewModel()
        XCTAssertEqual(app.viewMode, .standard)
    }
}
