import XCTest
@testable import SudoCommander

final class CopilotOfficeReaderTests: XCTestCase {
    private let word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    private let spreadsheet = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private let presentation = "http://schemas.openxmlformats.org/presentationml/2006/main"
    private let drawing = "http://schemas.openxmlformats.org/drawingml/2006/main"
    private let rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    private func archive(_ parts: [(String, String)]) -> Data {
        var zip = ZipWriter()
        for (path, xml) in parts { zip.addStored(path: path, data: Data(xml.utf8)) }
        return zip.finish()
    }

    private func relationships(_ body: String) -> String {
        #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\#(body)</Relationships>"#
    }

    private func document(_ body: String) -> String {
        #"<w:document xmlns:w="\#(word)"><w:body>\#(body)</w:body></w:document>"#
    }

    private func read(_ parts: [(String, String)], as format: String) async throws -> CopilotReadResult {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("SCOffice-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Sample." + format, isDirectory: false)
        try archive(parts).write(to: url)
        let item = try CopilotInventoryEntry(id: 1, isTarget: false, relativePath: url.lastPathComponent,
                                             url: url, stamp: CopilotFileStamp(url))
        let result = try await CopilotDocumentReader.read(item, ocr: false)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["Sample." + format])
        return result
    }

    private func reject(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CopilotOfficeReader.read(data, format: "docx", into: CopilotReadBuffer()), file: file, line: line)
    }

    func test_DOCX_HeadingsParagraphsTablesRunsAndHiddenStyles() async throws {
        let body = """
        <w:p><w:pPr><w:pStyle w:val="TitleStyle"/></w:pPr><w:r><w:t>Chapter 1</w:t></w:r></w:p>
        <w:p><w:r><w:t>Alpha</w:t><w:tab/><w:t>Beta</w:t></w:r>
        <w:r><w:rPr><w:vanish/></w:rPr><w:t>HIDDEN</w:t></w:r><w:del><w:r><w:t>DELETED</w:t></w:r></w:del>
        <w:r><w:rPr><w:rStyle w:val="Inherited"/></w:rPr><w:t>PRIVATE</w:t></w:r>
        <w:r><w:rPr><w:vanish w:val="0"/></w:rPr><w:br/><w:t>Visible &amp; readable</w:t></w:r></w:p>
        <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Cell A</w:t></w:r></w:p></w:tc>
        <w:tc><w:p><w:r><w:t>Cell B</w:t></w:r></w:p></w:tc></w:tr>
        <w:tr><w:trPr><w:hidden/></w:trPr><w:tc><w:p><w:r><w:t>INVISIBLE</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
        """
        let styles = """
        <w:styles xmlns:w="\(word)">
          <w:style w:styleId="TitleStyle"><w:name w:val="Heading 1"/></w:style>
          <w:style w:styleId="PrivateStyle"><w:rPr><w:webHidden/></w:rPr></w:style>
          <w:style w:styleId="Inherited"><w:basedOn w:val="PrivateStyle"/></w:style>
        </w:styles>
        """
        let rels = relationships(#"<Relationship Id="m" Type="\#(rel)/officeDocument" Target="/custom/content.xml"/>"#)
        let parts = [("_rels/.rels", rels), ("custom/content.xml", document(body)), ("word/styles.xml", styles)]
        let result = try await read(parts, as: "docx")
        XCTAssertEqual(result.passages.count, 2)
        XCTAssertEqual(result.passages.first?.text, "Chapter 1\nAlpha\tBeta\nVisible & readable")
        XCTAssertTrue(result.passages.first?.location.contains("1–2") == true)
        let table = try XCTUnwrap(result.passages.last)
        XCTAssertTrue(result.passages.allSatisfy { !$0.location.contains("Chapter 1") })
        XCTAssertTrue(table.location.contains(" · "))
        XCTAssertTrue(table.text.contains("1 = Cell A"))
        XCTAssertTrue(table.text.contains("2 = Cell B"))
        XCTAssertFalse(table.text.contains("INVISIBLE"))
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func test_XLSX_OnlyVisibleValuesAndCachedResultsWithCoordinates() async throws {
        let workbook = """
        <workbook xmlns="\(spreadsheet)" xmlns:r="\(rel)"><sheets>
          <sheet name="Costs" r:id="main"/><sheet name="HIDDEN" state="veryHidden" r:id="other"/>
        </sheets></workbook>
        """
        let rels = relationships(#"<Relationship Id="main" Type="\#(rel)/worksheet" Target="worksheets/sheet8.xml"/>"#)
        let shared = """
        <sst xmlns="\(spreadsheet)"><si><r><t>Pro</t></r><r><t>ject</t></r><rPh><t>PHONETIC</t></rPh></si></sst>
        """
        let sheet = """
        <worksheet xmlns="\(spreadsheet)"><cols><col min="2" max="3" hidden="1"/><col min="3" max="3" width="0"/></cols>
        <sheetData>
          <row r="2"><c r="A2" t="s"><v>0</v></c><c r="B2"><v>PRIVATE</v></c><c r="C2"><v>PRIVATE</v></c>
            <c r="D2"><f>NEVER_EVALUATE</f><v>42</v></c><c r="E2"><f>NO_CACHE</f></c></row>
          <row r="3" hidden="true"><c r="A3"><v>HIDDEN</v></c></row>
          <row><c r="AA7" t="inlineStr"><is><t>Note</t></is></c><c t="b"><v>1</v></c></row>
        </sheetData></worksheet>
        """
        let result = try await read([("xl/workbook.xml", workbook), ("xl/_rels/workbook.xml.rels", rels),
                                     ("xl/sharedStrings.xml", shared), ("xl/worksheets/sheet8.xml", sheet)], as: "xlsx")
        XCTAssertEqual(result.passages.map(\.text), ["A2 = Project | D2 = 42", "AA7 = Note | AB7 = TRUE"])
        XCTAssertTrue(result.passages.allSatisfy { $0.location.contains("Costs") })
        XCTAssertTrue(result.passages.first?.location.contains("A2–D2") == true)
        XCTAssertGreaterThanOrEqual(result.warnings.count, 2)
    }

    func test_XLSX_DecodesSharedStringEscapesExactlyOnce() async throws {
        let workbook = """
        <workbook xmlns="\(spreadsheet)" xmlns:r="\(rel)"><sheets><sheet name="List" r:id="main"/></sheets></workbook>
        """
        let rels = relationships(#"<Relationship Id="main" Type="\#(rel)/worksheet" Target="sheet.xml"/>"#)
        let shared = """
        <sst xmlns="\(spreadsheet)">
          <si><t>_x0041_ and _x005F_x0041_</t></si>
          <si><r><t>Line_x000A_</t></r><r><t>_x005F_x000A_</t></r></si>
          <si><t>safe_x0000_text_x202E_end</t></si>
        </sst>
        """
        let sheet = """
        <worksheet xmlns="\(spreadsheet)"><sheetData>
          <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
          <row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2" t="inlineStr"><is><t>_xD83D__xDE00_ _x1G4A_</t></is></c></row>
        </sheetData></worksheet>
        """
        let result = try await read([("xl/workbook.xml", workbook), ("xl/_rels/workbook.xml.rels", rels),
                                     ("xl/sharedStrings.xml", shared), ("xl/sheet.xml", sheet)], as: "xlsx")
        XCTAssertEqual(result.passages.map(\.text), ["A1 = A and _x0041_ | B1 = Line\n_x000A_",
                                                    "A2 = safe text end | B2 = \u{1F600} _x1G4A_"])
    }

    func test_XLSX_SkipsCellsWithSuppressedNumberFormat() async throws {
        let workbook = """
        <workbook xmlns="\(spreadsheet)" xmlns:r="\(rel)"><sheets><sheet name="List" r:id="main"/></sheets></workbook>
        """
        let rels = relationships(#"<Relationship Id="main" Type="\#(rel)/worksheet" Target="sheet.xml"/>"#)
        let styles = """
        <styleSheet xmlns="\(spreadsheet)"><numFmts><numFmt numFmtId="165" formatCode=";;;"/></numFmts>
        <cellXfs><xf numFmtId="0"/><xf numFmtId="165"/></cellXfs></styleSheet>
        """
        let sheet = """
        <worksheet xmlns="\(spreadsheet)"><cols><col min="3" max="3" style="1"/></cols>
        <sheetData><row r="1"><c r="A1"><v>42</v></c><c r="B1" s="1"><v>51</v></c><c r="C1"><v>65</v></c></row>
        <row r="2" s="1"><c r="A2"><v>77</v></c></row></sheetData></worksheet>
        """
        let result = try await read([("xl/workbook.xml", workbook), ("xl/_rels/workbook.xml.rels", rels),
                                     ("xl/styles.xml", styles), ("xl/sheet.xml", sheet)], as: "xlsx")
        XCTAssertEqual(result.passages.map(\.text), ["A1 = 42"])
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func test_PPTX_PresentationOrderNotesAndHiddenGroups() async throws {
        let main = """
        <p:presentation xmlns:p="\(presentation)" xmlns:r="\(rel)">
          <p:sldIdLst><p:sldId id="93" r:id="first"/><p:sldId id="85" r:id="second"/></p:sldIdLst>
        </p:presentation>
        """
        let links = relationships("""
        <Relationship Id="first" Type="\(rel)/slide" Target="slides/slide2.xml"/>
        <Relationship Id="second" Type="\(rel)/slide" Target="slides/slide1.xml"/>
        """)
        let notes = relationships(#"<Relationship Id="note" Type="\#(rel)/notesSlide" Target="../notesSlides/notes1.xml"/>"#)
        func shape(_ text: String) -> String {
            "<p:sp><p:txBody><a:p><a:r><a:t>\(text)</a:t></a:r></a:p></p:txBody></p:sp>"
        }
        let visible = """
        <p:sld xmlns:p="\(presentation)" xmlns:a="\(drawing)">
        \(shape("Visible"))
        <p:grpSp><p:nvGrpSpPr><p:cNvPr hidden="1"/></p:nvGrpSpPr>\(shape("PRIVATE"))</p:grpSp>
        </p:sld>
        """
        let hidden = #"<p:sld xmlns:p="\#(presentation)" xmlns:a="\#(drawing)" show="0">\#(shape("HIDDEN"))</p:sld>"#
        let note = #"<p:notes xmlns:p="\#(presentation)" xmlns:a="\#(drawing)">\#(shape("Speaker notes"))</p:notes>"#
        let result = try await read([("ppt/presentation.xml", main), ("ppt/_rels/presentation.xml.rels", links),
                                     ("ppt/slides/slide2.xml", visible), ("ppt/slides/slide1.xml", hidden),
                                     ("ppt/slides/_rels/slide2.xml.rels", notes), ("ppt/notesSlides/notes1.xml", note)], as: "pptx")
        XCTAssertEqual(result.passages.map(\.text), ["Visible", "Speaker notes"])
        XCTAssertTrue(result.passages.allSatisfy { $0.location.contains("1") })
        XCTAssertNotEqual(result.passages.first?.location, result.passages.last?.location)
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func test_XMLRejectsEntitiesExternalTargetsTraversalAndExcessiveDepth() {
        let valid = document("<w:p><w:r><w:t>OK</w:t></w:r></w:p>")
        let dtd = #"<!DOCTYPE w:document [<!ENTITY probe SYSTEM "file:///nonexistent">]>"#
        let internalEntity = #"<!DOCTYPE w:document [<!ENTITY probe "expanded">]>"#
        for prefix in [dtd, internalEntity, #"<?xml version="1.0" encoding="UTF-7"?>"#] {
            reject(archive([("word/document.xml", prefix + valid.replacingOccurrences(of: "OK", with: "&probe;"))]))
        }
        for destination in ["https://example.invalid/a.xml", "file:///a.xml", "../word/document.xml",
                            "%2E%2E/word/document.xml", "%2Fword/document.xml", "//host/document.xml"] {
            let links = relationships(#"<Relationship Id="a" Type="\#(rel)/officeDocument" Target="\#(destination)"/>"#)
            reject(archive([("word/document.xml", valid), ("_rels/.rels", links)]))
        }
        let external = relationships("""
        <Relationship Id="a" Type="\(rel)/officeDocument" TargetMode="External" Target="word/document.xml"/>
        """)
        reject(archive([("word/document.xml", valid), ("_rels/.rels", external)]))
        let deep = String(repeating: "<w:p>", count: 81) + String(repeating: "</w:p>", count: 81)
        reject(archive([("word/document.xml", document(deep))]))
    }

    func test_ZIPRejectsMismatchedHeadersEncryptionOversizeDuplicateMacroAndInvalidCRC() throws {
        let xml = document("<w:p><w:r><w:t>OK</w:t></w:r></w:p>")
        let part = ("word/document.xml", xml)
        let zip = archive([part])
        let offset = try XCTUnwrap(zip.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound)
        for index in [0, 6, 8, 30, offset + 8, offset + 16, offset + 42, zip.count - 11, zip.count - 9] {
            var damaged = zip
            damaged[index] ^= 1
            reject(damaged)
        }
        var huge = zip
        huge[offset + 27] = 1
        reject(huge)
        reject(archive([part, ("word/DOCUMENT.xml", xml)]))
        reject(archive([part, ("word/vbaProject.bin", "data")]))
        reject(archive([part, ("../word.xml", "data")]))
        reject(archive([part, ("word/settings.xml", #"<w:settings xmlns:w="\#(word)"><w:documentProtection/></w:settings>"#)]))
        reject(Data(zip.prefix(20)))
    }
}
