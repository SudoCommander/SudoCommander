import AppKit
import PDFKit
import XCTest
@testable import SudoCommander

final class CopilotDocumentReaderTests: XCTestCase {
    private var root: URL!
    private let files = FileManager.default

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("SCRead-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try files.removeItem(at: root) }
    }

    private func entry(_ url: URL) throws -> CopilotInventoryEntry {
        try CopilotInventoryEntry(id: 1, isTarget: false, relativePath: url.lastPathComponent, url: url, stamp: CopilotFileStamp(url))
    }

    private func write(_ data: Data, _ name: String = "Sample.txt") throws -> CopilotInventoryEntry {
        let url = root.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url)
        return try entry(url)
    }

    private func rejected(_ item: CopilotInventoryEntry, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await CopilotDocumentReader.read(item, ocr: false)
            XCTFail("Unexpectedly read \(item.relativePath)", file: file, line: line)
        } catch { }
    }

    func test_SupportedFormatsDoNotIncludeMacrosLegacyOfficeOrDirectories() throws {
        for ext in ["TXT", "md", "markdown", "csv", "PDF", "DOCX", "xlsx", "pptx"] {
            XCTAssertTrue(CopilotDocumentReader.supports(try write(Data(), "Allowed." + ext)))
        }
        for ext in ["doc", "xls", "ppt", "docm", "xlsm", "pptm", "rtf", "zip", "html", "exe"] {
            XCTAssertFalse(CopilotDocumentReader.supports(try write(Data(), "Other." + ext)))
        }
        let folder = root.appendingPathComponent("Folder.txt", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertFalse(CopilotDocumentReader.supports(try entry(folder)))
    }

    func test_RealTextHandlingPreservesLineNumbersAndUnicodeButRemovesFormatControls() async throws {
        let text = "\r\nÜbersicht\r\nA,B\rZ\u{202e}X\n🍎"
        for encoding in [String.Encoding.utf8, .utf16] {
            let item = try write(XCTUnwrap(text.data(using: encoding)), "Sheet.csv")
            let result = try await CopilotDocumentReader.read(item, ocr: false)
            XCTAssertTrue(result.warnings.isEmpty)
            let passage = try XCTUnwrap(result.passages.first)
            XCTAssertEqual(passage.text, "Übersicht\nA,B\nZ X\n🍎")
            XCTAssertTrue(passage.location.contains("2–5"))
            XCTAssertFalse(passage.location.contains(root.path))
        }
        let empty = try await CopilotDocumentReader.read(write(Data()), ocr: false)
        XCTAssertTrue(empty.passages.isEmpty)
        XCTAssertFalse(empty.warnings.isEmpty)
        await rejected(try write(Data([65, 0, 66])))
        await rejected(try write(Data([0xC0, 0xAF])))
    }

    func test_PerDocumentAndLongLineLimitsNeverBreakSurrogatePairs() async throws {
        let line = String(repeating: "a", count: 2_499) + String(repeating: "🍎", count: 60_000)
        let result = try await CopilotDocumentReader.read(write(Data(line.utf8), "Notes.md"), ocr: false)
        let text = result.passages.map(\.text).joined()
        XCTAssertTrue(line.hasPrefix(text))
        XCTAssertEqual(text.utf16.count, 89_999)
        XCTAssertTrue(result.passages.allSatisfy { $0.text.utf16.count <= 2_500 && $0.location.contains("1") })
        XCTAssertFalse(result.warnings.isEmpty)
        let lines = String(repeating: "Short\n", count: 18 * 181)
        let many = try await CopilotDocumentReader.read(write(Data(lines.utf8), "Many.markdown"), ocr: false)
        XCTAssertEqual(many.passages.count, 180)
        XCTAssertFalse(many.warnings.isEmpty)
    }

    func test_ReplacedSymlinkHiddenSensitiveAndOversizedSourcesFailClosed() async throws {
        let item = try write(Data("first".utf8))
        try files.moveItem(at: item.url, to: root.appendingPathComponent("Old.txt"))
        let replacement = try write(Data("other".utf8))
        await rejected(item)
        try files.removeItem(at: item.url)
        try files.createSymbolicLink(at: item.url, withDestinationURL: root.appendingPathComponent("Old.txt"))
        await rejected(replacement)
        await rejected(try write(Data("hidden".utf8), ".Hidden.txt"))
        await rejected(try write(Data("unapproved".utf8), "Credentials.txt"))
        let large = try write(Data(), "Large.txt")
        let writer = try FileHandle(forWritingTo: large.url)
        try writer.truncate(atOffset: 32 * 1_024 * 1_024 + 1)
        try writer.close()
        await rejected(try entry(large.url))
    }

    func test_PreCancelledReadCannotReturnAPartialResult() async throws {
        let item = try write(Data("hello".utf8))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CopilotDocumentReader.read(item, ocr: false)
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
    }

    static func writeImageOnlyPDF(to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 900, height: 350)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 900, height: 350, bitsPerComponent: 8,
                                             bytesPerRow: 3600, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(box)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        NSAttributedString(string: "Dokument 2026", attributes: [.font: NSFont.systemFont(ofSize: 85), .foregroundColor: NSColor.black])
            .draw(at: CGPoint(x: 56, y: 130))
        NSGraphicsContext.restoreGraphicsState()
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.draw(try XCTUnwrap(bitmap.makeImage()), in: box)
        context.endPDFPage()
        context.closePDF()
    }

    func test_PDFFormatOnlyText_OffersOCRAndReadsOnlyOnRequest() throws {
        for code in ["200C", "200D", "FEFF", "FFFD", "0041"] {
            let input = mappedPDF(code)
            let initial = CopilotReadBuffer()
            try CopilotPDFReader.read(input, ocr: false, into: initial) { _ in
                XCTFail("No OCR without consent")
                return ""
            }
            let ordinary = code == "0041"
            XCTAssertEqual(initial.result().skippedPagesWithoutOCR, !ordinary, code)
            let output = CopilotReadBuffer()
            var calls = 0
            try CopilotPDFReader.read(input, ocr: true, into: output) { _ in calls += 1; return "Recognized" }
            XCTAssertEqual(calls, ordinary ? 0 : 1, code)
            XCTAssertEqual(output.result().passages.map(\.text), [ordinary ? "A" : "Recognized"], code)
        }
    }

    /// The page draws a visible A. Its text mapping can contain just an invisible format character.
    private func mappedPDF(_ code: String) -> Data {
        func stream(_ body: String) -> String {
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        let table = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Test-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <00> <FF>
        endcodespacerange
        1 beginbfchar
        <41> <\(code)>
        endbfchar
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 360 240]"
                + " /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>",
            stream("BT /F1 32 Tf 50 120 Td (A) Tj ET"),
            stream(table)
        ]
        var pdf = "%PDF-1.6\n"
        var refs = "0000000000 65535 f \n"
        for (index, body) in objects.enumerated() {
            refs += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 7\n\(refs)trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(pdf.utf8)
    }

    func test_LocalVisionReadsAnImageOnlyPDF() async throws {
        let url = root.appendingPathComponent("Raster.pdf", isDirectory: false)
        try Self.writeImageOnlyPDF(to: url)
        let item = try entry(url)
        let without = try await CopilotDocumentReader.read(item, ocr: false)
        XCTAssertTrue(without.passages.isEmpty)
        XCTAssertTrue(without.skippedPagesWithoutOCR)
        let result = try await CopilotDocumentReader.read(item, ocr: true)
        XCTAssertFalse(result.skippedPagesWithoutOCR)
        XCTAssertTrue(result.passages.first?.text.contains("Dokument 2026") == true, "\(result)")
    }

    private func pdf(pages: Int, encrypted: Bool = false) throws -> CopilotInventoryEntry {
        let url = root.appendingPathComponent("Example.pdf", isDirectory: false)
        var box = CGRect(x: 0, y: 0, width: 400, height: 100)
        let protection = [kCGPDFContextOwnerPassword: "owner", kCGPDFContextUserPassword: "demo"]
        let settings = encrypted ? protection as CFDictionary : nil
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, settings))
        for number in 1...pages {
            context.beginPDFPage(nil)
            if number == 1 || number > 200 {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                NSAttributedString(string: "Reference \(number)", attributes: [.font: NSFont.systemFont(ofSize: 14)])
                    .draw(at: CGPoint(x: 10, y: 40))
                NSGraphicsContext.restoreGraphicsState()
            }
            context.endPDFPage()
        }
        context.closePDF()
        return try entry(url)
    }

    func test_PDFPageReferencesAndSkipsImagePagesWhenOCROff() async throws {
        let result = try await CopilotDocumentReader.read(pdf(pages: 201), ocr: false)
        XCTAssertEqual(result.passages.count, 1)
        XCTAssertEqual(result.passages.first?.text, "Reference 1")
        XCTAssertTrue(result.passages.first?.location.contains("1") == true)
        XCTAssertTrue(result.warnings.contains { $0.contains("200") })
        XCTAssertGreaterThanOrEqual(result.warnings.count, 2)
        await rejected(try write(Data("not a PDF".utf8), "Bad.pdf"))
        let locked = try pdf(pages: 1, encrypted: true)
        XCTAssertTrue(CGPDFDocument(locked.url as CFURL)?.isEncrypted == true)
        await rejected(locked)
    }

    func test_PDFSkipsPossibleAnnotationCoversForBothTextAndOCR() throws {
        let original = try pdf(pages: 2)
        let document = try XCTUnwrap(PDFDocument(url: original.url))
        for index in 0..<2 {
            let page = try XCTUnwrap(document.page(at: index))
            let cover = PDFAnnotation(bounds: page.bounds(for: .mediaBox), forType: .square, withProperties: nil)
            cover.interiorColor = .black
            page.addAnnotation(cover)
        }
        let bytes = try XCTUnwrap(document.dataRepresentation())
        let skipped = CopilotReadBuffer()
        try CopilotPDFReader.read(bytes, ocr: false, into: skipped)
        XCTAssertFalse(skipped.result().skippedPagesWithoutOCR)
        let output = CopilotReadBuffer()
        try CopilotPDFReader.read(bytes, ocr: true, into: output) { _ in
            XCTFail("OCR must not inspect content below a cover")
            return "Covered"
        }
        XCTAssertTrue(output.result().passages.isEmpty)
        XCTAssertFalse(output.result().warnings.isEmpty)
    }

    func test_PDFRecognitionOnlyOnEmptyPagesAndAtMostThirtyAttempts() throws {
        let data = try Data(contentsOf: pdf(pages: 32).url)
        let output = CopilotReadBuffer()
        var calls = 0
        try CopilotPDFReader.read(data, ocr: true, into: output) { image in
            calls += 1
            XCTAssertLessThanOrEqual(max(image.width, image.height), 2_048)
            return "recognized"
        }
        let result = output.result()
        XCTAssertEqual(calls, 30)
        XCTAssertEqual(result.passages.count, 31)
        XCTAssertEqual(result.passages.first?.text, "Reference 1")
        XCTAssertTrue(result.passages.dropFirst().allSatisfy { $0.location.contains("OCR") && $0.text == "recognized" })
        XCTAssertTrue(result.warnings.contains { $0.contains("30") })
    }
}
