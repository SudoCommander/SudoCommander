import XCTest
import SwiftUI
@testable import SudoCommander

/// Regression test: the list columns must fit the visible width after the
/// listing loads. The vertical scroller can appear later (listing loaded after
/// the table was built, taller list rows). It shrinks the visible width without
/// a frame change, and the last column (Kind) ended up under the scroller.
///
/// Second regression: the fit must subtract the inset and row padding of the
/// table style (`horizontalColumnOverhead`). Without that, the Kind column
/// ended beyond the visible edge, and its text was clipped without an ellipsis,
/// in both views.
@MainActor
final class ColumnFitTests: XCTestCase {

    private static let viewModeKey = "SudoCommander.ViewMode"
    /// Stored Name widths per scope. The test sets them small, so a Name cap would leave
    /// a visible gap on any screen size. `tearDown` restores the user's values.
    private static let nameWidthKeys = ["SudoCommander.ColumnWidth.standard.name", "SudoCommander.ColumnWidth.list.name"]
    private var savedViewMode: Any?
    private var savedNameWidths: [String: Any] = [:]
    private var root: URL!

    override func setUp() async throws {
        savedViewMode = UserDefaults.standard.object(forKey: Self.viewModeKey)
        for key in Self.nameWidthKeys {
            savedNameWidths[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.set(150.0, forKey: key)
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ColumnFit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<60 {
            try Data(count: 10).write(to: root.appendingPathComponent("file-\(index).md"))
        }
    }

    override func tearDown() async throws {
        for key in Self.nameWidthKeys {
            if let value = savedNameWidths[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        // Setting `viewMode` persists it; restore the user's choice.
        if let savedViewMode {
            UserDefaults.standard.set(savedViewMode, forKey: Self.viewModeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.viewModeKey)
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tables(in: $0) }
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 20_000_000)
            view.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Width computation (pure)

    private let fixed: [(preferred: CGFloat, min: CGFloat)] = [(86, 52), (129, 110), (110, 80)]

    /// Regression (List view): a stored Name width capped the Name column and left a gap at
    /// the right edge of a wide panel. Name fills the rest, up to its maximum.
    func test_FittedWidths_WidePanel_NameFillsToRightEdge() {
        let fitted = NativeFileTableView.fittedWidths(available: 939, fixed: fixed, nameMin: 72, nameMax: 1200)
        XCTAssertEqual(fitted.fixed, [86, 129, 110], "fixed columns keep their preferred widths")
        XCTAssertEqual(fitted.name, 939 - 325)
        XCTAssertEqual(fitted.fixed.reduce(0, +) + fitted.name, 939, "flush with the right edge")
    }

    func test_FittedWidths_NarrowPanel_ShrinksFixedProportionally() {
        // 350 is above the sum of all minimum widths (314); below that the columns cannot fit.
        let fitted = NativeFileTableView.fittedWidths(available: 350, fixed: fixed, nameMin: 72, nameMax: 1200)
        XCTAssertEqual(fitted.name, 72, "Name drops to its minimum first")
        XCTAssertLessThanOrEqual(fitted.fixed.reduce(0, +) + fitted.name, 350)
        for (width, column) in zip(fitted.fixed, fixed) {
            XCTAssertGreaterThanOrEqual(width, column.min)
        }
    }

    func test_FittedWidths_NameCappedAtItsMaximum() {
        let fitted = NativeFileTableView.fittedWidths(available: 3000, fixed: fixed, nameMin: 72, nameMax: 1200)
        XCTAssertEqual(fitted.name, 1200)
    }

    func test_FittedWidths_KeepUnequalCustomColumnsInsideNarrowPanel() {
        let columns: [(preferred: CGFloat, min: CGFloat)] = [(260, 52), (110, 110), (80, 80)]
        let fitted = NativeFileTableView.fittedWidths(available: 405, fixed: columns, nameMin: 140, nameMax: 1200)
        XCTAssertEqual(fitted.fixed, [75, 110, 80])
        XCTAssertEqual(fitted.name, 140)
        XCTAssertEqual(fitted.fixed.reduce(0, +) + fitted.name, 405)
    }

    // MARK: - Style overhead

    /// The overhead subtracted by the fit must be what NSTableView itself adds to the column
    /// widths when it sizes its frame to the content (a table outside a scroll view).
    func test_HorizontalColumnOverhead_MatchesTheTableContentWidth() {
        for style in [NSTableView.Style.automatic, .inset, .fullWidth, .plain] {
            for spacing in [CGFloat(0), 3] {
                let table = NSTableView()
                table.style = style
                table.intercellSpacing = NSSize(width: spacing, height: 0)
                for (index, width) in [CGFloat(309), 80, 152, 150].enumerated() {
                    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("column\(index)"))
                    column.width = width
                    table.addTableColumn(column)
                }
                table.tile()
                let columns = table.tableColumns.reduce(CGFloat(0)) { $0 + $1.width }
                XCTAssertEqual(table.horizontalColumnOverhead, table.frame.width - columns,
                               "style \(style.rawValue), spacing \(spacing)")
                if style == .inset && spacing == 0 {
                    XCTAssertGreaterThan(table.horizontalColumnOverhead, 0, "the inset style is not flush with its columns")
                }
            }
        }
    }

    // MARK: - Live table

    func test_ColumnsFitVisibleWidth_AfterListingLoads() async throws {
        for mode in [FileViewMode.standard, .list] {
            let suite = "ColumnFit-\(UUID().uuidString)"
            addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
            let persistence = PanelTabsPersistence(defaults: UserDefaults(suiteName: suite)!)
            let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
            let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
            let app = AppViewModel(testingLeft: left, right: right)
            app.viewMode = mode

            let hosting = NSHostingView(rootView: ContentView().environmentObject(app).environmentObject(CopilotSession()))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 600),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            try await settle(hosting)

            // Load AFTER the tables exist, as the app does.
            left.reload()
            right.reload()
            for _ in 0..<300 where left.items.count < 61 || right.items.count < 61 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await settle(hosting)

            let found = tables(in: hosting)
            XCTAssertEqual(found.count, 2, "\(mode): both panels show a table")
            for table in found {
                // Both scroller styles: legacy scrollers take width, overlay ones do not.
                let scrollView = try XCTUnwrap(table.enclosingScrollView)
                for scrollerStyle in [NSScroller.Style.legacy, .overlay] {
                    scrollView.scrollerStyle = scrollerStyle
                    try await settle(hosting)
                    let context = "\(mode), scroller style \(scrollerStyle.rawValue)"
                    let visible = scrollView.contentView.bounds.width
                    let last = table.numberOfColumns - 1
                    // NSTableView grows its frame beyond the visible width only when the content
                    // (columns plus the style's inset and padding) does not fit.
                    XCTAssertLessThanOrEqual(table.frame.width, visible, "\(context): columns must not extend beyond the visible width")
                    XCTAssertLessThanOrEqual(table.frameOfCell(atColumn: last, row: 0).maxX, visible,
                                             "\(context): the Kind text must end inside the visible width")
                    // The right margin mirrors the style's left inset; more would be a gap.
                    let rightMargin = visible - table.rect(ofColumn: last).maxX
                    XCTAssertLessThanOrEqual(rightMargin, table.rect(ofColumn: 0).minX + 2, "\(context): columns must reach the right edge")
                }
            }
        }
    }
}
