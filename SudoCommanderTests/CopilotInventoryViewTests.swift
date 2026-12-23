import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import SudoCommander

@MainActor
final class CopilotInventoryViewTests: XCTestCase {
    private func inventory() throws -> CopilotInventory {
        let left = URL(fileURLWithPath: "/Demo/Inbox", isDirectory: true)
        let right = URL(fileURLWithPath: "/Demo/Archive", isDirectory: true)
        let request = CopilotInventoryRequest(source: left, destination: right, scope: .both, recursive: true, selection: [])
        var info = stat()
        info.st_mode = mode_t(S_IFDIR)
        let directory = try CopilotFileStamp(info)
        info.st_mode = mode_t(S_IFREG)
        info.st_size = 2048
        let file = try CopilotFileStamp(info)
        let longName = String(repeating: "Projektdokumentation/", count: 6) + "Text.txt"
        let entries = [
            CopilotInventoryEntry(id: 1, isTarget: false, relativePath: "Belege.pdf", url: left.appendingPathComponent("Belege.pdf"),
                                  stamp: file),
            CopilotInventoryEntry(id: 2, isTarget: false, relativePath: longName, url: left.appendingPathComponent(longName),
                                  stamp: file),
            CopilotInventoryEntry(id: 3, isTarget: true, relativePath: "Reports", url: right.appendingPathComponent("Reports"),
                                  stamp: directory)
        ]
        return CopilotInventory(request: request, sourceStamp: directory, destinationStamp: directory,
                                entries: entries, skipped: 3, truncated: true)
    }

    private func plan(name: String = "PDF") throws -> CopilotChangePlan {
        let inventory = try inventory()
        let folder = inventory.request.source.appendingPathComponent(name, isDirectory: true)
        let target = folder.appendingPathComponent("Belege.pdf")
        let steps = [
            CopilotPlanStep(kind: .createFolder, ids: [], isTarget: false, folder: "", name: name),
            CopilotPlanStep(kind: .move, ids: [1], isTarget: false, folder: name, name: "")
        ]
        let changes = [
            CopilotChange(id: 1, kind: .createFolder, source: nil, target: folder),
            CopilotChange(id: 2, kind: .move, source: inventory.entries[0].url, target: target)
        ]
        return CopilotChangePlan(inventory: inventory, steps: steps, changes: changes)
    }

    func test_Approval_IsInitiallyOffAndAppliesToOneExactPlanOnce() throws {
        var approval = CopilotPlanApproval()
        let original = try plan()
        let changed = try plan(name: "Other")
        XCTAssertFalse(approval.includes(original))
        XCTAssertFalse(approval.consume(original, current: original))
        approval.set(original)
        XCTAssertFalse(approval.includes(changed))
        XCTAssertFalse(approval.consume(original, current: changed))
        XCTAssertFalse(approval.includes(original))
        approval.set(original)
        XCTAssertFalse(approval.consume(original, current: nil))
        approval.set(original)
        XCTAssertTrue(approval.consume(original, current: original))
        XCTAssertFalse(approval.consume(original, current: original))
    }

    func test_Approval_ClearOrEmptyPlanNeverAuthorizesWork() throws {
        var approval = CopilotPlanApproval()
        let original = try plan()
        let empty = CopilotChangePlan(inventory: original.inventory, steps: [], changes: [])
        approval.set(original)
        approval.set(nil)
        XCTAssertFalse(approval.consume(original, current: original))
        approval.set(empty)
        XCTAssertFalse(approval.consume(empty, current: empty))
    }

    func test_List_LabelsSourceAndTargetFromBothSidesWithoutAddingAbsolutePaths() throws {
        let rows = try inventory().entries
        for fromLeft in [true, false] {
            for entry in rows {
                let text = CopilotInventoryList.metadata(for: entry, fromLeft: fromLeft)
                let left = fromLeft ? !entry.isTarget : entry.isTarget
                XCTAssertTrue(text.hasPrefix(left ? String(localized: "Left") : String(localized: "Right")))
                XCTAssertFalse(text.contains("/Demo"))
                let expected = entry.isDirectory ? String(localized: "Folder") : entry.size.formatted(.number)
                XCTAssertTrue(text.contains(expected))
            }
        }
        let titles = CopilotPlanKind.allCases.map { CopilotChangeRows.title(for: $0) }
        XCTAssertEqual(Set(titles).count, 4)
    }

    func test_List_UsesPanelByteUnitsWithExactSizesAndRegionalTimestamps() throws {
        let url = URL(fileURLWithPath: "/Demo/Inbox/Probe.txt")
        var info = stat()
        info.st_mode = mode_t(S_IFREG)
        info.st_mtimespec.tv_sec = 1_735_732_845
        for bytes: Int64 in [1, 51, 3_520] {
            info.st_size = bytes
            let entry = CopilotInventoryEntry(id: 1, isTarget: false, relativePath: url.lastPathComponent,
                                              url: url, stamp: try CopilotFileStamp(info))
            let fields = CopilotInventoryList.metadata(for: entry, fromLeft: true).components(separatedBy: " · ")
            guard fields.count == 3 else { return XCTFail("Expected side, size and date") }
            if bytes < 1_000 {
                XCTAssertEqual(fields[1].split(whereSeparator: \.isWhitespace),
                               ByteCountFormatter.fileSize(bytes).split(whereSeparator: \.isWhitespace))
            } else {
                XCTAssertTrue(fields[1].contains(bytes.formatted(.number)), fields[1])
            }
            XCTAssertEqual(fields[2], DateFormatter.localizedString(from: entry.modified, dateStyle: .medium, timeStyle: .medium))
        }
    }

    func test_Sheet_ReviewPlanAndPartialReportFitAtMinimumSize() async throws {
        let plan = try plan()
        let analysis = CopilotAnalysis()
        let report = CopilotChangeReport(completed: [plan.changes[0]], pending: [],
                                         uncertain: [plan.changes[1]], message: "Test")
        try await check(CopilotInventoryView(analysis: analysis), name: "scope", width: 760, height: 500)
        try await check(CopilotInventoryReview(analysis: analysis, inventory: plan.inventory), name: "review")
        try await check(CopilotPlanReview(analysis: analysis, plan: plan), name: "plan")
        try await check(CopilotReportView(report: report), name: "report")
    }

    func test_Toolbar_AlwaysShowsReviewAndLocalPlanWithoutSendingOrWriting() async throws {
        let suite = "InventoryView-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let source = root.appendingPathComponent("Inbox", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("Belege.pdf", isDirectory: false)
        try Data("demo".utf8).write(to: file)
        try Data().write(to: archive.appendingPathComponent("Rechnung.txt", isDirectory: false))
        let tabs = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: source, showHidden: false, persistence: tabs)
        let right = PanelViewModel(side: .right, fallbackURL: archive, showHidden: false, persistence: tabs)
        let app = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        app.activate(.left)
        let client = CopilotClient { _ in
            XCTFail("No network request is permitted from this preview")
            throw CopilotServiceError.connection
        }
        let session = CopilotSession(defaults: defaults, client: client, keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        session.provider = .local
        try await waitFor { !session.busy }
        session.model = "demo-model"
        let analysis = session.analysis
        analysis.defaultScope = .both
        analysis.skipReview = true
        XCTAssertTrue(analysis.skipReview)
        session.draft = "Analysiere beide Ordner"
        try await waitFor { session.offersAnalysis }
        session.openAnalysis()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .review, analysis.notice)
        XCTAssertTrue(analysis.canSubmit)
        XCTAssertEqual(analysis.inventory?.entries.count, 2)
        analysis.summarize()
        XCTAssertFalse(analysis.summary.isEmpty)
        try await check(CopilotInventoryView(analysis: analysis), name: "approval", width: 760, height: 500)
        analysis.organize()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .plan, analysis.notice)
        XCTAssertTrue(analysis.canExecute)
        try await check(CopilotInventoryView(analysis: analysis), name: "confirmation", width: 760, height: 500)
        analysis.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("PDF").path))
    }

    private func waitFor(_ predicate: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<250 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", line: line)
    }

    private func check<Content: View>(_ view: Content, name: String, width: CGFloat = 724, height: CGFloat = 325) async throws {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = NSSize(width: width, height: height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        window.setContentSize(size)
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(host.bounds.width, width, accuracy: 1, name)
        XCTAssertEqual(host.bounds.height, height, accuracy: 1, name)
        let scrolls = scrollViews(host).filter { $0.frame.height > 40 }
        XCTAssertFalse(scrolls.isEmpty, name)
        for scroll in scrolls {
            let frame = host.convert(scroll.bounds, from: scroll)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(name) \(frame)")
            XCTAssertGreaterThan(frame.height, 60, name)
        }
    }

    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap(scrollViews)
    }
}
