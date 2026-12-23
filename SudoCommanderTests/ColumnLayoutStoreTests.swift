import XCTest
@testable import SudoCommander

/// `ColumnLayoutStore` keeps a separate layout per view (Standard, List).
/// Covered: reset and save per scope, independence of the scopes, the fallback
/// live → user default → factory, the one-time migration of the old global keys,
/// and the one-time cleanup of auto-filled Name widths.
final class ColumnLayoutStoreTests: XCTestCase {

    /// Dedicated suite: the test host is the real app. Its live tables write the
    /// same `.standard` scope keys during the test run, which made the tests flaky.
    /// A private suite isolates the store under test.
    private static let suiteName = "SudoCommanderTests.ColumnLayoutStore"
    private let defaults = UserDefaults(suiteName: ColumnLayoutStoreTests.suiteName)!
    private var standardStore: ColumnLayoutStore { ColumnLayoutStore(scope: .standard, defaults: defaults) }
    private var listStore: ColumnLayoutStore { ColumnLayoutStore(scope: .list, defaults: defaults) }
    private let ids = ["name", "size", "date", "type"]
    private let migrationFlagKey = "SudoCommander.ColumnLayoutMigratedV2"
    private let nameCleanupFlagKey = "SudoCommander.ColumnNameAutofillCleanupV1"

    // MARK: Key helper

    private func scopedKeys(_ scope: String) -> [String] {
        var keys = [
            "SudoCommander.ColumnOrder.\(scope)",
            "SudoCommander.UserDefaultColumnOrder.\(scope)"
        ]
        for id in ids {
            keys.append("SudoCommander.ColumnWidth.\(scope).\(id)")
            keys.append("SudoCommander.UserDefaultColumnWidth.\(scope).\(id)")
        }
        return keys
    }

    private var legacyKeys: [String] {
        var keys = ["SudoCommander.ColumnOrder", "SudoCommander.UserDefaultColumnOrder"]
        for id in ids {
            keys.append("SudoCommander.ColumnWidth.\(id)")
            keys.append("SudoCommander.UserDefaultColumnWidth.\(id)")
        }
        return keys
    }

    private var allKeys: [String] {
        scopedKeys("standard") + scopedKeys("list") + legacyKeys + [migrationFlagKey, nameCleanupFlagKey]
    }

    private var saved: [String: Any?] = [:]

    override func setUp() {
        super.setUp()
        for key in allKeys { saved[key] = defaults.object(forKey: key) }
        for key in allKeys { defaults.removeObject(forKey: key) }
    }

    override func tearDown() {
        for (key, value) in saved {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    // MARK: Reset / Save per scope

    func test_Reset_RemovesLiveKeysAndOrder() {
        let store = standardStore
        store.saveWidth(999, for: "name")
        store.saveWidth(333, for: "size")
        store.saveOrder(["type", "date", "size", "name"])
        XCTAssertEqual(store.width(for: "size", defaultWidth: 86), 333)

        store.reset()

        for id in ids {
            XCTAssertNil(defaults.object(forKey: "SudoCommander.ColumnWidth.standard.\(id)"),
                         "live key \(id) should be removed")
        }
        XCTAssertNil(defaults.object(forKey: "SudoCommander.ColumnOrder.standard"))
        XCTAssertEqual(store.width(for: "size", defaultWidth: 86), 86)
        XCTAssertEqual(store.order(), store.defaultColumnOrder())
    }

    func test_SaveAsUserDefault_StoresSnapshot() {
        let store = standardStore
        XCTAssertFalse(store.hasUserDefault())

        store.saveAsUserDefault(order: ["type", "name", "size", "date"],
                                widths: ["name": 500, "size": 90, "date": 130, "type": 75])

        XCTAssertTrue(store.hasUserDefault())
        XCTAssertEqual(store.defaultColumnOrder(), ["type", "name", "size", "date"])
    }

    func test_Width_FallsBackToUserDefault_WhenNoLiveValue() {
        let store = standardStore
        store.saveAsUserDefault(order: store.defaultColumnOrder(),
                                widths: ["name": 500, "size": 90, "date": 130, "type": 75])

        XCTAssertEqual(store.width(for: "type", defaultWidth: 110), 75)
        XCTAssertEqual(store.width(for: "size", defaultWidth: 86), 90)
    }

    func test_LiveWidth_OverridesUserDefault() {
        let store = standardStore
        store.saveAsUserDefault(order: store.defaultColumnOrder(), widths: ["type": 75])
        store.saveWidth(200, for: "type")
        XCTAssertEqual(store.width(for: "type", defaultWidth: 110), 200)
    }

    func test_Reset_RestoresUserDefault_NotFactory() {
        let store = standardStore
        store.saveAsUserDefault(order: store.defaultColumnOrder(), widths: ["type": 75])
        store.saveWidth(200, for: "type")
        XCTAssertEqual(store.width(for: "type", defaultWidth: 110), 200)

        store.reset()

        XCTAssertEqual(store.width(for: "type", defaultWidth: 110), 75)
        XCTAssertTrue(store.hasUserDefault(), "User default survives the reset")
    }

    // MARK: Scope independence (the core of the feature)

    func test_StandardAndListScopes_AreIndependent() {
        let standard = standardStore
        let list = listStore

        standard.saveWidth(300, for: "name")
        list.saveWidth(500, for: "name")

        XCTAssertEqual(standard.width(for: "name", defaultWidth: 419), 300)
        XCTAssertEqual(list.width(for: "name", defaultWidth: 419), 500)

        // Resetting one view leaves the other untouched.
        standard.reset()
        XCTAssertEqual(standard.width(for: "name", defaultWidth: 419), 419)
        XCTAssertEqual(list.width(for: "name", defaultWidth: 419), 500)
    }

    func test_CleanupAutofilledNameWidths_RemovesNameLiveKeys_KeepsOthers() {
        // Simulate auto-fill artifacts (Name) in both scopes + legacy …
        defaults.set(402.0, forKey: "SudoCommander.ColumnWidth.name")
        defaults.set(402.0, forKey: "SudoCommander.ColumnWidth.standard.name")
        defaults.set(428.0, forKey: "SudoCommander.ColumnWidth.list.name")
        // … and a REAL fixed-column width that must be preserved.
        defaults.set(150.0, forKey: "SudoCommander.ColumnWidth.standard.size")
        defaults.removeObject(forKey: nameCleanupFlagKey)

        ColumnLayoutStore.cleanupAutofilledNameWidthsIfNeeded(defaults: defaults)

        XCTAssertNil(defaults.object(forKey: "SudoCommander.ColumnWidth.standard.name"))
        XCTAssertNil(defaults.object(forKey: "SudoCommander.ColumnWidth.list.name"))
        XCTAssertNil(defaults.object(forKey: "SudoCommander.ColumnWidth.name"))
        // Fixed-column width NOT touched.
        XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.standard.size"), 150.0)
        XCTAssertTrue(defaults.bool(forKey: nameCleanupFlagKey))

        // Second run = no-op (flag set): a name width set afterwards stays.
        defaults.set(360.0, forKey: "SudoCommander.ColumnWidth.standard.name")
        ColumnLayoutStore.cleanupAutofilledNameWidthsIfNeeded(defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.standard.name"), 360.0)
    }

    func test_UserDefault_IsPerScope() {
        standardStore.saveAsUserDefault(order: standardStore.defaultColumnOrder(),
                                                     widths: ["type": 75])
        XCTAssertTrue(standardStore.hasUserDefault())
        XCTAssertFalse(listStore.hasUserDefault(),
                       "List has no saved default of its own")
    }

    // MARK: Migration

    func test_Migration_CopiesLegacyKeysIntoBothScopes() {
        // Simulate old global values + clear the flag (migration still pending).
        defaults.set(444.0, forKey: "SudoCommander.ColumnWidth.name")
        defaults.set(["type", "name", "size", "date"], forKey: "SudoCommander.ColumnOrder")
        defaults.set(77.0, forKey: "SudoCommander.UserDefaultColumnWidth.type")
        defaults.set(["name", "size", "date", "type"], forKey: "SudoCommander.UserDefaultColumnOrder")
        defaults.removeObject(forKey: migrationFlagKey)

        ColumnLayoutStore.migrateLegacyLayoutIfNeeded(defaults: defaults)

        // Copied into BOTH namespaces.
        for scope in ["standard", "list"] {
            XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.\(scope).name"), 444.0)
            XCTAssertEqual(defaults.stringArray(forKey: "SudoCommander.ColumnOrder.\(scope)"),
                           ["type", "name", "size", "date"])
            XCTAssertEqual(defaults.double(forKey: "SudoCommander.UserDefaultColumnWidth.\(scope).type"), 77.0)
        }
        XCTAssertTrue(defaults.bool(forKey: migrationFlagKey), "flag set → runs only once")
    }

    func test_Migration_IsIdempotent_DoesNotOverwriteExistingScopeValues() {
        // Scope already has its own value; migration must NOT overwrite it.
        defaults.set(200.0, forKey: "SudoCommander.ColumnWidth.standard.name")
        defaults.set(444.0, forKey: "SudoCommander.ColumnWidth.name") // old global value
        defaults.removeObject(forKey: migrationFlagKey)

        ColumnLayoutStore.migrateLegacyLayoutIfNeeded(defaults: defaults)

        XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.standard.name"), 200.0,
                       "existing scope value is preserved")
        // List was empty → gets the old global value.
        XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.list.name"), 444.0)

        // Second run is a no-op (flag already set).
        defaults.set(444.0, forKey: "SudoCommander.ColumnWidth.name")
        ColumnLayoutStore.migrateLegacyLayoutIfNeeded(defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: "SudoCommander.ColumnWidth.standard.name"), 200.0)
    }
}
