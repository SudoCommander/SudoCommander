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

    func test_LocalVisionReadsAnImageOnlyPDF() async throws {
        let url = root.appendingPathComponent("Raster.pdf", isDirectory: false)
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
        let item = try entry(url)
        let without = try await CopilotDocumentReader.read(item, ocr: false)
        XCTAssertTrue(without.passages.isEmpty)
        let result = try await CopilotDocumentReader.read(item, ocr: true)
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
