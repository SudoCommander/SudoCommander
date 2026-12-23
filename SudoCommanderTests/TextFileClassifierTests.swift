import XCTest
import CoreGraphics
import Darwin
@testable import SudoCommander

/// The F3/F4 classification: which files count as text and open in the built-in
/// viewer instead of the system tool, and which are PDFs for the PDF viewer.
final class TextFileClassifierTests: XCTestCase {

    func test_BookmarkBytesWithoutFinderMetadataNeverBecomeText() throws {
        let url = try makeFile(name: "download.txt", content: Data("book\0\0\0\0mark\0\0\0\0".utf8))
        XCTAssertFalse(TextFileClassifier.isTextLike(url))
        XCTAssertTrue(TextFileClassifier.isTextLike(try makeFile(name: "book.txt", content: Data("bookmark".utf8))))
    }

    // MARK: - Test setup: temporary directory per test run

    private var tempDir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
        tempDir = base.appendingPathComponent("TextFileClassifierTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeFile(name: String, content: Data) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try content.write(to: url)
        return url
    }

    private func makeFile(name: String, contentString: String) throws -> URL {
        try makeFile(name: name, content: Data(contentString.utf8))
    }

    // MARK: - PDF detection (dedicated viewer)

    func test_PDFExtension_IsPDF_andNotText() throws {
        // Realistic PDF: %PDF header + binary bytes (real PDFs are binary).
        var data = Data("%PDF-1.4\n".utf8)
        data.append(contentsOf: [0x00, 0x01, 0xFF, 0xFE, 0x80, 0x0A])
        let url = try makeFile(name: "doc.pdf", content: data)
        XCTAssertTrue(TextFileClassifier.isPDF(url))
        XCTAssertFalse(TextFileClassifier.isTextLike(url),
                       "a PDF must not end up in the text viewer")
        XCTAssertFalse(TextFileClassifier.isRichDocument(url))
    }

    static var onePageASCIIPDF: Data {
        // A legal one-page PDF can consist entirely of printable ASCII plus CR/LF.
        var document = "%PDF-1.4\r\n"
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>",
                       "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources <<>> >>"]
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(document.utf8.count)
            document += "\(index + 1) 0 obj\r\n\(object)\r\nendobj\r\n"
        }
        let xref = document.utf8.count
        document += "xref\r\n0 4\r\n0000000000 65535 f\r\n"
        for offset in offsets { document += String(format: "%010d 00000 n\r\n", offset) }
        document += "trailer\r\n<< /Size 4 /Root 1 0 R >>\r\nstartxref\r\n\(xref)\r\n%%EOF\r\n"
        return Data(document.utf8)
    }

    func test_ValidASCIIOnlyPDFIsNeverAnEditableTextCandidate() throws {
        for name in ["one-page.pdf", "misleading.txt", "extensionless"] {
            let url = try makeFile(name: name, content: Self.onePageASCIIPDF)
            XCTAssertEqual(CGPDFDocument(url as CFURL)?.numberOfPages, 1)
            XCTAssertTrue(TextFileClassifier.isPDF(url))
            XCTAssertFalse(TextFileClassifier.isTextLike(url), "the plain-text editor must not rewrite a PDF")
            XCTAssertEqual(try Data(contentsOf: url), Self.onePageASCIIPDF)
        }
        for text in ["PDF examples begin with %PDF-1.4\n", "%PDF-example\n", "%PDF-1.4 examples in source\n"] {
            XCTAssertTrue(TextFileClassifier.isTextLike(try makeFile(name: "notes.txt", contentString: text)))
        }
    }

    func test_UpperCasePDFExtension_IsPDF() throws {
        let url = try makeFile(name: "REPORT.PDF", contentString: "%PDF-1.7\n")
        XCTAssertTrue(TextFileClassifier.isPDF(url))
    }

    func test_BinaryDocumentContainersDoNotBecomeWritableWithATextName() throws {
        // ZIP (OOXML/ODT and empty ZIP) and OLE (legacy Word): the signature rules out text,
        // but does not identify the contained document type. Use the generic viewer.
        let signatures: [[UInt8]] = [[0x50, 0x4B, 0x03, 0x04], [0x50, 0x4B, 0x05, 0x06],
                                     [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]]
        for signature in signatures {
            let url = try makeFile(name: "renamed.txt", content: Data(signature + [0, 1, 2, 3]))
            XCTAssertEqual(TextFileClassifier.kind(of: url), .other)
            XCTAssertEqual(try FileViewerRouter.route(fileURL: url), .quickLookPanel)
        }
        XCTAssertTrue(TextFileClassifier.isTextLike(try makeFile(name: "notes.txt", contentString: "PK, see you soon")))
    }

    func test_NonPDF_IsNotPDF() throws {
        XCTAssertFalse(TextFileClassifier.isPDF(try makeFile(name: "a.txt", contentString: "hi")))
        XCTAssertFalse(TextFileClassifier.isPDF(try makeFile(name: "b.docx", content: Data([0x50, 0x4B]))))
    }

    func test_DeniedDocumentDoesNotUseAnExtensionOnlyViewerOrProbeRemoteItems() throws {
        try XCTSkipIf(geteuid() == 0, "root bypasses file permissions")
        for name in ["blocked.pdf", "blocked.docx"] {
            let url = try makeFile(name: name, contentString: "fixture")
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
            XCTAssertThrowsError(try FileViewerRouter.route(fileURL: url)) { error in
                XCTAssertTrue(error.localizedDescription.contains(name))
            }
            XCTAssertEqual(try FileViewerRouter.route(fileURL: url, isRemote: true), .remoteDownload)
            XCTAssertEqual(try FileViewerRouter.route(fileURL: url, isDirectoryLike: true), .quickLookPanel)
        }
    }

    // MARK: - Stage 1: extension whitelist

    func test_KnownTextExtensions_AreText() throws {
        let extensions = ["txt", "md", "swift", "py", "sh", "json", "yaml", "html", "css",
                          "ts", "go", "rs", "sql", "toml", "ini", "conf"]
        for ext in extensions {
            let url = try makeFile(name: "sample.\(ext)", contentString: "hello")
            XCTAssertTrue(TextFileClassifier.isTextLike(url),
                          "File with extension .\(ext) should be classified as text")
        }
    }

    func test_UpperCaseExtension_IsText() throws {
        let url = try makeFile(name: "README.MD", contentString: "# title")
        XCTAssertTrue(TextFileClassifier.isTextLike(url),
                      "extension comparison is case-insensitive")
    }

    // MARK: - Stage 2: filename whitelist

    func test_Makefile_NoExtension_IsText() throws {
        let url = try makeFile(name: "Makefile", contentString: "all:\n\techo hi\n")
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    func test_Dockerfile_NoExtension_IsText() throws {
        let url = try makeFile(name: "Dockerfile",
                               contentString: "FROM alpine:3\nCMD echo hi\n")
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    func test_DotBashrc_IsText() throws {
        let url = try makeFile(name: ".bashrc", contentString: "export PS1='$ '\n")
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    // MARK: - Stage 4: content-sniff shebang

    func test_ShebangFile_WithoutExtension_IsText() throws {
        let url = try makeFile(name: "start",
                               contentString: "#!/bin/bash\necho start\n")
        XCTAssertTrue(TextFileClassifier.isTextLike(url),
                      "A shebang file without an extension must be detected")
    }

    func test_ShebangPython_WithoutExtension_IsText() throws {
        let url = try makeFile(name: "run",
                               contentString: "#!/usr/bin/env python3\nprint('hi')\n")
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    // MARK: - Stage 4: BOM detection

    func test_Utf8BomFile_NoExtension_IsText() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("Hello with BOM".utf8))
        let url = try makeFile(name: "with-bom", content: data)
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    func test_Utf16LeBomFile_NoExtension_IsText() throws {
        let url = try makeFile(name: "utf16le", content: Data([0xFF, 0xFE, 0x68, 0x00, 0x69, 0x00]))
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    // MARK: - Stage 4: plain UTF-8 and empty files

    func test_PlainUtf8File_NoExtension_NoShebang_IsText() throws {
        let url = try makeFile(name: "notes",
                               contentString: "Just some accented letters: ÉÀÇ café façade.")
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }

    func test_EmptyFile_IsText() throws {
        let url = try makeFile(name: "empty", content: Data())
        XCTAssertTrue(TextFileClassifier.isTextLike(url),
                      "Empty files are harmless and count as text")
    }

    // MARK: - Stage 4: binary files are rejected

    func test_FileWithNulByte_IsNotText() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0x57, 0x6F, 0x72, 0x6C, 0x64])
        let url = try makeFile(name: "binary.dat", content: data)
        XCTAssertFalse(TextFileClassifier.isTextLike(url),
                       "a file containing a NUL byte must be rejected as binary")
    }

    func test_PureBinaryFile_IsNotText() throws {
        // Random high bytes are almost never valid UTF-8; the NUL byte makes
        // the result certain.
        var data = Data()
        for _ in 0..<512 { data.append(UInt8.random(in: 128...255)) }
        data.append(0)
        let url = try makeFile(name: "random", content: data)
        XCTAssertFalse(TextFileClassifier.isTextLike(url))
    }

    // MARK: - Symbolic links count by their target

    func test_SymbolicLink_CountsByItsTarget() throws {
        func link(_ name: String, to target: URL) throws -> URL {
            let url = tempDir.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            return url
        }
        let text = try makeFile(name: "notes.txt", contentString: "plain text")
        let binary = try makeFile(name: "image.bin", content: Data([0x00, 0xFF, 0x00, 0xFF]))

        XCTAssertTrue(TextFileClassifier.isTextLike(try link("shortcut", to: text)),
                      "a link to a text file opens in the built-in viewer")
        XCTAssertFalse(TextFileClassifier.isTextLike(try link("looks-like.txt", to: binary)),
                       "the target decides, not the link's own name")
        XCTAssertFalse(TextFileClassifier.isTextLike(try link("to-folder", to: tempDir)))
        XCTAssertFalse(TextFileClassifier.isTextLike(
            try link("dangling.txt", to: tempDir.appendingPathComponent("missing.txt"))))
    }

    func test_Plist_BinaryIsRejected_XMLIsAccepted() throws {
        let payload: [String: Any] = ["Title": "SudoCommander", "Count": 42]
        let binaryData = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        let xmlData = try PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
        let binaryURL = try makeFile(name: "binary.plist", content: binaryData)
        let xmlURL = try makeFile(name: "xml.plist", content: xmlData)

        XCTAssertFalse(TextFileClassifier.isTextLike(binaryURL), "binary plists must not open in the text editor")
        XCTAssertTrue(TextFileClassifier.isTextLike(xmlURL), "XML plists remain editable text")
    }

    func test_PDFAndRichDocument_RejectFIFO_AndFollowSymlinks() throws {
        let pdfFIFO = tempDir.appendingPathComponent("trap.pdf")
        let docxFIFO = tempDir.appendingPathComponent("trap.docx")
        XCTAssertEqual(mkfifo(pdfFIFO.path, 0o600), 0)
        XCTAssertEqual(mkfifo(docxFIFO.path, 0o600), 0)
        XCTAssertFalse(TextFileClassifier.isPDF(pdfFIFO))
        XCTAssertFalse(TextFileClassifier.isRichDocument(docxFIFO))

        let realPDF = try makeFile(name: "real.pdf", content: Data("%PDF-1.4\n\0".utf8))
        let realDocx = try makeFile(name: "real.docx", content: Data([0x50, 0x4B, 0x03, 0x04]))
        let pdfLink = tempDir.appendingPathComponent("pdf-shortcut")
        let docxLink = tempDir.appendingPathComponent("docx-shortcut")
        try FileManager.default.createSymbolicLink(at: pdfLink, withDestinationURL: realPDF)
        try FileManager.default.createSymbolicLink(at: docxLink, withDestinationURL: realDocx)
        XCTAssertTrue(TextFileClassifier.isPDF(pdfLink))
        XCTAssertTrue(TextFileClassifier.isRichDocument(docxLink))
    }

    func test_UTF8MultiByteAt4KBSniffBoundary_StillClassifiedAsText() throws {
        // 4095 ASCII bytes + 3-byte UTF-8 "€" (0xE2 0x82 0xAC) splits the character across 4096 bytes.
        var data = Data(repeating: 0x61, count: 4095)
        data.append(Data("€ trailing text".utf8))
        let url = try makeFile(name: "utf8-boundary", content: data)
        XCTAssertTrue(TextFileClassifier.isTextLike(url))
    }
}

@MainActor
extension PanelFeedbackTests {
    func test_F4UnreadableTextReportsFileNameWithoutOpeningAnyEditor() async throws {
        try XCTSkipIf(geteuid() == 0, "root bypasses file permissions")
        let app = app()
        let url = app.left.currentURL.appendingPathComponent("unreadable.txt")
        try Data("plain text".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        await app.left.load()
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == url.lastPathComponent }?.id))

        // Check the actual read failure independently of the file mode.
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor < 0 else {
            Darwin.close(descriptor)
            return XCTFail("The mode-000 fixture is still readable")
        }
        let failure = errno
        guard failure == EACCES else { return XCTFail("Expected EACCES, got errno \(failure)") }

        XCTAssertThrowsError(try FileViewerRouter.route(fileURL: url)) { error in
            XCTAssertTrue(error.localizedDescription.contains(url.lastPathComponent))
        }
        var external: [URL] = []
        XCTAssertThrowsError(try app.edit(openExternally: { external.append($0) })) { error in
            guard let refusal = error as? FileOperationError else { return XCTFail("Expected FileOperationError, got \(error)") }
            XCTAssertTrue(refusal.message.contains(url.lastPathComponent), refusal.message)
        }
        XCTAssertEqual(external, [])
        XCTAssertNil(app.sourceViewerRequest)
    }

    func test_F4ReadableTextStillOpensTheBuiltInEditor() async throws {
        let app = app()
        let url = app.left.currentURL.appendingPathComponent("readable.txt")
        try Data("plain text".utf8).write(to: url)
        await app.left.load()
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == url.lastPathComponent }?.id))
        try app.edit(openExternally: { _ in XCTFail("Readable text belongs in the built-in editor") })
        let request = try XCTUnwrap(app.sourceViewerRequest)
        XCTAssertTrue(request.editable)
        XCTAssertEqual(request.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
    }
}
