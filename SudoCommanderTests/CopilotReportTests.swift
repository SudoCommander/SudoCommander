import XCTest
@testable import SudoCommander

final class CopilotReportTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("SCReport-" + UUID().uuidString, isDirectory: true)
    private var left: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var right: URL { root.appendingPathComponent("Other", isDirectory: true) }

    override func setUpWithError() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        try files.createDirectory(at: left, withIntermediateDirectories: false)
        try files.createDirectory(at: right, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try files.removeItem(at: root) }

    private func source(_ id: Int, file: Int = 1, name: String = "Bücher.PDF") -> CopilotDocumentSource {
        .init(id: id, fileID: file, name: name, location: "Page \(id) & notes", text: "RAW_EXCERPT_\(id)")
    }

    private func finding(_ ids: [Int], title: String = "Design", id: Int = 1) -> CopilotFinding {
        .init(id: id, title: title, summary: "=HYPERLINK(\"https://example.invalid\")\n<img src='bad'> ![x](file:///a)",
              audience: "+2+3", objectives: "@Test _x003D_ </t><f>1</f><t>", sourceIDs: ids)
    }

    private func report(_ findings: [CopilotFinding]? = nil, sources: [CopilotDocumentSource]? = nil) -> CopilotDocumentReport {
        .init(question: "What is new?", sources: sources ?? [source(2), source(4), source(7, file: 2, name: "Uncited.txt")],
              findings: findings ?? [finding([4, 2])])
    }

    private func parts(_ url: URL) throws -> [String: String] {
        let data = try Data(contentsOf: url)
        var xml: [String: String] = [:]
        for entry in try ZipReader.entries(in: data) {
            let bytes = try ZipReader.extract(entry, from: data, limit: 1_000_000)
            XCTAssertTrue(XMLParser(data: bytes).parse(), entry.path)
            let text = try XCTUnwrap(String(data: bytes, encoding: .utf8))
            XCTAssertFalse(text.contains("TargetMode=\"External\""))
            XCTAssertFalse(text.contains("RAW_EXCERPT"))
            XCTAssertFalse(text.contains("Uncited.txt"))
            XCTAssertFalse(text.contains("Page 7"))
            XCTAssertFalse(text.contains(root.path))
            xml[entry.path] = text
        }
        XCTAssertNotNil(xml["[Content_Types].xml"])
        XCTAssertNotNil(xml["_rels/.rels"])
        return xml
    }

    func test_Markdown_PlainTextNoActiveLinksImagesOrOriginalExcerpts() async throws {
        let url = root.appendingPathComponent("report.md")
        try await CopilotReportExport.write(report(), to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        for expected in ["What is new?", "Design", "Bücher.PDF", "Page 4", "Page 2", "&lt;img", "\\!\\[x\\]"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
        for forbidden in ["<img", "![x]", "https://", "file://", "Uncited.txt", "Page 7", "RAW_EXCERPT", root.path] {
            XCTAssertFalse(text.contains(forbidden), forbidden)
        }
    }

    func test_DOCX_ValidWordImportWithCitationsAndNoFieldsOrMarkup() async throws {
        let url = root.appendingPathComponent("report.docx")
        try await CopilotReportExport.write(report(), to: url)
        let xml = try parts(url)
        XCTAssertEqual(xml.count, 3)
        let document = try XCTUnwrap(xml["word/document.xml"])
        XCTAssertFalse(document.contains("<w:fld"))
        XCTAssertFalse(document.contains("<w:hyperlink"))
        XCTAssertFalse(document.contains("<img"))
        let read = Process()
        read.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        read.arguments = ["-convert", "txt", "-stdout", url.path]
        let result = Pipe()
        read.standardOutput = result
        try read.run()
        let bytes = try result.fileHandleForReading.readToEnd()
        read.waitUntilExit()
        XCTAssertEqual(read.terminationStatus, 0)
        let text = try XCTUnwrap(String(data: XCTUnwrap(bytes), encoding: .utf8))
        for expected in ["Design", "What is new?", "Bücher.PDF", "Page 4 & notes", "Page 2 & notes", "+2+3", "@Test"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
    }

    func test_XLSX_OnlyLiteralTextNoFormulaOrRelationshipInjection() async throws {
        let url = root.appendingPathComponent("Report.XLSX")
        try await CopilotReportExport.write(report(), to: url)
        let xml = try parts(url)
        XCTAssertEqual(xml.count, 7)
        let findings = try XCTUnwrap(xml["xl/worksheets/sheet1.xml"])
        let sources = try XCTUnwrap(xml["xl/worksheets/sheet2.xml"])
        XCTAssertTrue(findings.contains("What is new?"))
        XCTAssertTrue(findings.contains("=HYPERLINK("))
        XCTAssertTrue(findings.contains("_x005F_x003D_"))
        XCTAssertTrue(findings.contains("&lt;f&gt;1&lt;/f&gt;"))
        XCTAssertTrue(findings.contains("[4]  [2]"))
        XCTAssertTrue(sources.contains("Bücher.PDF"))
        XCTAssertTrue(sources.contains("Page 4 &amp; notes"))
        for sheet in [findings, sources] {
            XCTAssertFalse(sheet.contains("<f>"))
            XCTAssertFalse(sheet.contains("<hyperlink"))
            XCTAssertEqual(sheet.components(separatedBy: "<c r=").count, sheet.components(separatedBy: "t=\"inlineStr\"").count)
        }
    }

    func test_XLSX_ExportAndReadPreserveLiteralEscapeSequences() async throws {
        let url = root.appendingPathComponent("Report.xlsx")
        let citation = source(1, name: "Course_x0041_.pdf")
        let item = finding([1], title: "Codes _x0041_ and _x005F_")
        try await CopilotReportExport.write(report([item], sources: [citation]), to: url)
        let output = CopilotReadBuffer()
        try CopilotOfficeReader.read(Data(contentsOf: url), format: "xlsx", into: output)
        let rows = output.result().passages.map(\.text)
        let findingRow = try XCTUnwrap(rows.first { $0.hasPrefix("A4 = 1 | ") })
        XCTAssertTrue(findingRow.contains("B4 = \(item.title) | "), findingRow)
        XCTAssertTrue(findingRow.contains("E4 = \(item.objectives) | "), findingRow)
        XCTAssertTrue(rows.contains("A3 = [1] | B3 = \(citation.name) | C3 = \(citation.location)"))
    }

    func test_Export_RejectsMissingOrAmbiguousReferencesAndUnknownFormats() async throws {
        let path = CopilotDocumentSource(id: 2, fileID: 1, name: "Bücher.PDF", location: root.path, text: "RAW_EXCERPT")
        let invalid = [report([finding([])]), report([finding([999])]), report(sources: [source(2), source(4), source(4)]),
                       report([finding([2])], sources: [path]), report([finding([0])], sources: [source(0)]),
                       report([finding([2, 4])], sources: [source(2), source(4, name: "Other.pdf")])]
        let url = root.appendingPathComponent("report.md")
        for value in invalid {
            do {
                try await CopilotReportExport.write(value, to: url)
                XCTFail("Unverified citation")
            } catch { XCTAssertFalse(files.fileExists(atPath: url.path)) }
        }
        let unknown = root.appendingPathComponent("report.txt")
        do {
            try await CopilotReportExport.write(report(), to: unknown)
            XCTFail("Unsupported format")
        } catch { XCTAssertFalse(files.fileExists(atPath: unknown.path)) }
    }

    func test_Export_CollisionDanglingLinkAndLateRacePreserveAllExistingData() async throws {
        let original = root.appendingPathComponent("original.md")
        try Data("foreign".utf8).write(to: original)
        let broken = root.appendingPathComponent("link.md")
        try files.createSymbolicLink(at: broken, withDestinationURL: root.appendingPathComponent("missing"))
        for url in [original, broken] {
            do {
                try await CopilotReportExport.write(report(), to: url)
                XCTFail("Replacing an existing entry")
            } catch { XCTAssertEqual(try Data(contentsOf: original), Data("foreign".utf8)) }
        }
        XCTAssertTrue(try files.destinationOfSymbolicLink(atPath: broken.path).hasSuffix("missing"))
        let raced = left.appendingPathComponent("Race.docx")
        do {
            try await CopilotReportExport.write(report(), to: raced) { _ in
                try Data("late".utf8).write(to: raced)
            }
            XCTFail("Overwriting a late arrival")
        } catch {
            XCTAssertEqual(try files.contentsOfDirectory(atPath: left.path), ["Race.docx"])
            XCTAssertEqual(try Data(contentsOf: raced), Data("late".utf8))
        }
    }

    func test_Export_SwappedDirectoryCannotRedirectPublicationOrCleanup() async throws {
        let target = left.appendingPathComponent("report.md")
        let moved = root.appendingPathComponent("Saved", isDirectory: true)
        let foreign = right
        do {
            try await CopilotReportExport.write(report(), to: target) { temp in
                let parent = temp.deletingLastPathComponent()
                try FileManager.default.moveItem(at: parent, to: moved)
                try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: foreign)
                try Data("foreign".utf8).write(to: foreign.appendingPathComponent(temp.lastPathComponent))
            }
            XCTFail("Replaced destination")
        } catch {
            XCTAssertTrue(try files.contentsOfDirectory(atPath: moved.path).isEmpty)
            let entries = try files.contentsOfDirectory(at: foreign, includingPropertiesForKeys: nil)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(entries.first)), Data("foreign".utf8))
            XCTAssertFalse(files.fileExists(atPath: target.path))
        }
    }

    func test_Export_CancelAfterWriteDoesNotPublishOrLeaveHiddenFile() async throws {
        let target = right.appendingPathComponent("report.xlsx")
        let input = report()
        let task = Task {
            try await CopilotReportExport.write(input, to: target) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await task.value
            XCTFail("Cancelled write was published")
        } catch is CancellationError {
            XCTAssertTrue(try files.contentsOfDirectory(atPath: right.path).isEmpty)
        }
    }

    private func inventory() async throws -> CopilotInventory {
        try Data("original".utf8).write(to: left.appendingPathComponent("Bücher.PDF"))
        try Data("other".utf8).write(to: right.appendingPathComponent("Lesson.txt"))
        return try await CopilotInventoryScanner.scan(.init(source: left, destination: right, scope: .both,
                                                          recursive: false, selection: []))
    }

    func test_Rename_MultipleCitationsSameFilePreserveExtensionAndRequireAnotherApproval() async throws {
        let snapshot = try await inventory()
        let input = report([finding([2, 4], title: "Design.pdf")])
        XCTAssertTrue(CopilotReportPlan.canRename(input))
        let plan = try await CopilotReportPlan.rename(input, in: snapshot)
        XCTAssertEqual(plan.changes.count, 1)
        let change = try XCTUnwrap(plan.changes.first)
        XCTAssertEqual(change.kind, .rename)
        XCTAssertEqual(change.target.path, left.appendingPathComponent("Design.PDF").path)
        XCTAssertFalse(files.fileExists(atPath: change.target.path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(change.source)), Data("original".utf8))
        let result = await CopilotPlanEngine.run(plan) { _ in }
        XCTAssertEqual(result.completed, plan.changes, result.message)
        XCTAssertEqual(try Data(contentsOf: change.target), Data("original".utf8))
    }

    func test_Sort_OneTopicMaySpanBothSidesButCannotRenameMultipleFiles() async throws {
        let snapshot = try await inventory()
        let input = report([finding([1, 2, 3])], sources: [source(1), source(2), source(3, file: 2, name: "Lesson.txt")])
        XCTAssertFalse(CopilotReportPlan.canRename(input))
        XCTAssertTrue(CopilotReportPlan.canSort(input))
        let plan = try await CopilotReportPlan.sort(input, in: snapshot)
        XCTAssertEqual(plan.changes.map(\.kind), [.createFolder, .move, .createFolder, .move])
        XCTAssertTrue(plan.changes.allSatisfy { !files.fileExists(atPath: $0.target.path) })
        let result = await CopilotPlanEngine.run(plan) { _ in }
        XCTAssertEqual(result.completed, plan.changes, result.message)
        XCTAssertEqual(try Data(contentsOf: left.appendingPathComponent("Design/Bücher.PDF")), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("Design/Lesson.txt")), Data("other".utf8))
    }

    func test_Sort_EqualNamesFromSubfoldersStayDistinctInReportAndCannotShareDestination() async throws {
        let names = ["First", "Second"]
        for folder in names {
            let directory = left.appendingPathComponent(folder, isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data(folder.utf8).write(to: directory.appendingPathComponent("Lesson.txt"))
        }
        let snapshot = try await CopilotInventoryScanner.scan(.init(source: left, destination: nil, scope: .active,
                                                                    recursive: true, selection: []))
        let sources = snapshot.entries.filter { !$0.isDirectory }.map {
            CopilotDocumentSource(id: $0.id, fileID: $0.id, name: "Lesson.txt", location: "#\($0.id) · Line 1", text: "RAW_EXCERPT")
        }
        XCTAssertEqual(sources.count, 2)
        let input = report([finding(sources.map(\.id))], sources: sources)
        let url = right.appendingPathComponent("report.xlsx")
        try await CopilotReportExport.write(input, to: url)
        let xml = try XCTUnwrap(parts(url)["xl/worksheets/sheet2.xml"])
        for source in sources { XCTAssertTrue(xml.contains(source.location)) }
        do {
            _ = try await CopilotReportPlan.sort(input, in: snapshot)
            XCTFail("Two files would receive the same destination")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Lesson.txt"), error.localizedDescription)
            XCTAssertFalse(files.fileExists(atPath: left.appendingPathComponent("Design").path))
            for folder in names {
                let original = left.appendingPathComponent(folder).appendingPathComponent("Lesson.txt")
                XCTAssertEqual(try Data(contentsOf: original), Data(folder.utf8))
            }
        }
    }

    func test_Plans_RejectAmbiguousAssignmentsUnsafeTitlesMissingIDsAndStaleSources() async throws {
        let snapshot = try await inventory()
        let ambiguous = report([finding([2]), finding([4], title: "Second", id: 2)])
        for value in [ambiguous, report([finding([2], title: "../unsafe")]), report([finding([999])])] {
            XCTAssertFalse(CopilotReportPlan.canRename(value))
            XCTAssertFalse(CopilotReportPlan.canSort(value))
        }
        let wrongName = report([finding([2])], sources: [source(2, name: "Other.pdf")])
        let wrongID = report([finding([2])], sources: [source(2, file: 99)])
        for input in [wrongName, wrongID, ambiguous] {
            do {
                _ = try await CopilotReportPlan.sort(input, in: snapshot)
                XCTFail("Invalid reference")
            } catch { XCTAssertFalse(files.fileExists(atPath: left.appendingPathComponent("Design").path)) }
        }
        try Data("replacement".utf8).write(to: left.appendingPathComponent("Bücher.PDF"), options: .atomic)
        do {
            _ = try await CopilotReportPlan.rename(report(), in: snapshot)
            XCTFail("Replaced source")
        } catch { XCTAssertFalse(files.fileExists(atPath: left.appendingPathComponent("Design.PDF").path)) }
    }
}
