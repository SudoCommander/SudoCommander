import XCTest
import AppKit
@testable import SudoCommander

/// Text search in file contents ("Find text"): encodings, binary data, Office/ODF
/// containers, RTF and PDF, and the match stage of the recursive search.
final class ContentSearcherTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ContentSearcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func encoded(_ text: String, _ encoding: String.Encoding) -> [UInt8] {
        [UInt8](text.data(using: encoding)!)
    }

    // MARK: - Text encodings

    func test_PlainText_AllEncodings() throws {
        let text = "The Résumé and the invoice are due."
        let files: [(String, [UInt8])] = [
            ("utf8.txt", encoded(text, .utf8)),
            ("utf8-bom.txt", [0xEF, 0xBB, 0xBF] + encoded(text, .utf8)),
            ("utf16le-bom.txt", [0xFF, 0xFE] + encoded(text, .utf16LittleEndian)),
            ("utf16be-bom.txt", [0xFE, 0xFF] + encoded(text, .utf16BigEndian)),
            ("utf16le-nobom.txt", encoded(text, .utf16LittleEndian)),
            ("utf16be-nobom.txt", encoded(text, .utf16BigEndian)),
            ("ansi.txt", encoded(text, .windowsCP1252))
        ]
        for (name, bytes) in files {
            let url = try write(name, bytes)
            XCTAssertTrue(ContentSearcher.fileContains(url, text: "résumé and"), "\(name): accented phrase")
            XCTAssertTrue(ContentSearcher.fileContains(url, text: "INVOICE"), "\(name): case-insensitive")
            XCTAssertFalse(ContentSearcher.fileContains(url, text: "Credit note"), "\(name): absent text")
        }
        let ascii = try write("ascii.txt", encoded("plain ascii log line 42", .ascii))
        XCTAssertTrue(ContentSearcher.fileContains(ascii, text: "LOG LINE 42"))
    }

    func test_DiacriticSensitive_AndEmptyText() throws {
        let url = try write("a.txt", encoded("Résumé", .utf8))
        XCTAssertFalse(ContentSearcher.fileContains(url, text: "Resume"))
        XCTAssertFalse(ContentSearcher.fileContains(url, text: ""))
        XCTAssertFalse(ContentSearcher.fileContains(root.appendingPathComponent("missing.txt"), text: "x"))
    }

    func test_BomlessUTF16_Detection() {
        XCTAssertEqual(ContentSearcher.bomlessUTF16Encoding(Data(encoded("hello world", .utf16LittleEndian))),
                       .utf16LittleEndian)
        XCTAssertEqual(ContentSearcher.bomlessUTF16Encoding(Data(encoded("hello world", .utf16BigEndian))),
                       .utf16BigEndian)
        XCTAssertNil(ContentSearcher.bomlessUTF16Encoding(Data(encoded("hello world", .utf8))))
    }

    // MARK: - Binary data (e.g. legacy .doc/.xls)

    func test_Binary_FindsUTF16AndAnsiText() throws {
        let noise: [UInt8] = [0x00, 0x01, 0xD0, 0xCF, 0x11, 0x00, 0xFF]
        let utf16 = try write("legacy.doc", noise + encoded("Applicant Résumé", .utf16LittleEndian) + noise)
        XCTAssertTrue(ContentSearcher.fileContains(utf16, text: "applicant"))
        XCTAssertTrue(ContentSearcher.fileContains(utf16, text: "RÉSUMÉ"), "uppercased non-ASCII variant")
        let ansi = try write("legacy.xls", noise + encoded("Café Revenue", .windowsCP1252) + noise)
        XCTAssertTrue(ContentSearcher.fileContains(ansi, text: "café revenue"))
        XCTAssertFalse(ContentSearcher.fileContains(ansi, text: "Profit"))
    }

    // MARK: - ZIP containers

    /// Packs `files` (path → content) with the system `zip` tool.
    private func zip(_ name: String, _ files: [String: String], stored: Bool = false) throws -> URL {
        let source = root.appendingPathComponent("src-\(UUID().uuidString)")
        for (path, content) in files {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        let output = root.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = (stored ? ["-0"] : []) + ["-q", "-r", output.path] + Array(files.keys)
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return output
    }

    func test_Docx_TextAcrossRunsAndEntities() throws {
        let document = """
        <?xml version="1.0"?><w:document><w:body>\
        <w:p><w:r><w:t>Invo</w:t></w:r><w:r><w:t>ice No. 42 &amp; Co</w:t></w:r></w:p>\
        <w:p><w:r><w:t>Second paragraph</w:t></w:r></w:p></w:body></w:document>
        """
        for stored in [false, true] {
            let docx = try zip("letter-\(stored).docx", ["word/document.xml": document,
                                                         "[Content_Types].xml": "<Types/>"], stored: stored)
            XCTAssertTrue(ContentSearcher.fileContains(docx, text: "Invoice No. 42 & Co"), "stored=\(stored)")
            XCTAssertFalse(ContentSearcher.fileContains(docx, text: "w:document"), "tags are not text")
            XCTAssertFalse(ContentSearcher.fileContains(docx, text: "CoSecond"), "paragraphs stay separate")
        }
    }

    func test_Xlsx_SharedStrings_Pptx_Odt() throws {
        let xlsx = try zip("sheet.xlsx", ["xl/sharedStrings.xml": "<sst><si><t>Quarterly Report</t></si></sst>"])
        XCTAssertTrue(ContentSearcher.fileContains(xlsx, text: "quarterly report"))
        let pptx = try zip("slides.pptx", ["ppt/slides/slide1.xml": "<p:sld><a:p><a:r><a:t>Roadmap 2027</a:t></a:r></a:p></p:sld>"])
        XCTAssertTrue(ContentSearcher.fileContains(pptx, text: "Roadmap 2027"))
        let odt = try zip("text.odt", ["content.xml": "<office:text><text:p>Minutes of the Meeting</text:p></office:text>"])
        XCTAssertTrue(ContentSearcher.fileContains(odt, text: "minutes of the"))
        XCTAssertFalse(ContentSearcher.fileContains(odt, text: "office:text"))
    }

    func test_ZipReader_RejectsNonZip() {
        XCTAssertThrowsError(try ZipReader.entries(in: Data("no zip here".utf8))) { error in
            XCTAssertEqual(error as? ZipReader.ZipError, .notAZip)
        }
    }

    func test_PlainTextFromXML_BreaksParagraphs() {
        XCTAssertEqual(ContentSearcher.plainText(fromXML: "<w:p><w:t>End</w:t></w:p><w:p><w:t>Start</w:t></w:p>"),
                       " End  Start ")
        XCTAssertEqual(ContentSearcher.decodeEntities("A &lt;B&gt; &#233; &#xE9; &unknown;"), "A <B> é é &unknown;")
    }

    // MARK: - RTF and PDF

    func test_RTF() throws {
        let attributed = NSAttributedString(string: "Café Renovation Quote")
        let rtf = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let url = root.appendingPathComponent("quote.rtf")
        try rtf.write(to: url)
        XCTAssertTrue(ContentSearcher.fileContains(url, text: "café renovation"))
    }

    func test_PDF() throws {
        let url = root.appendingPathComponent("scan.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: "Delivery Note 7781", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            .draw(at: CGPoint(x: 20, y: 100))
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        XCTAssertTrue(ContentSearcher.fileContains(url, text: "delivery note 7781"))
        XCTAssertFalse(ContentSearcher.fileContains(url, text: "Invoice"))
    }

    // MARK: - Recursive search stage

    private func fileItem(_ url: URL) -> FileItem {
        FileItem(id: url.path, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                 kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "",
                 isHidden: false, isDirectoryLike: false)
    }

    private func link(_ name: String, to target: URL) throws -> FileItem {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return FileItem(id: url.path, url: url, name: name, displayName: name,
                        kind: .symbolicLink, size: 1, modificationDate: nil, typeDescription: "",
                        isHidden: false, isDirectoryLike: false)
    }

    private func collect(_ stream: AsyncThrowingStream<FileItem, Error>) async throws -> [String] {
        var names: [String] = []
        for try await item in stream { names.append(item.name) }
        return names
    }

    /// The stage reads every candidate, and its limit counts matches. So a match
    /// listed after many non-matching files is still found.
    func test_MatchesStage_LooksAtEveryCandidate_AndCapsMatches() async throws {
        var urls: [URL] = []
        for index in 0..<20 {
            urls.append(try write("filler\(index).txt", encoded("nothing here", .utf8)))
        }
        urls.append(try write("late.txt", encoded("the aurora at the end", .utf8)))
        urls.append(try write("later.txt", encoded("another aurora", .utf8)))
        let folder = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let items = urls.map(fileItem) + [FileItem(id: folder.path, url: folder, name: "sub", displayName: "sub",
                                                    kind: .directory, size: nil, modificationDate: nil,
                                                    typeDescription: "", isHidden: false, isDirectoryLike: true)]
        func source() -> AsyncThrowingStream<FileItem, Error> {
            AsyncThrowingStream { continuation in
                for item in items { continuation.yield(item) }
                continuation.finish()
            }
        }
        let filter = SearchQueryParser.parse("text:aurora")

        let all = try await collect(ContentSearcher.matches(in: source(), text: "aurora", prefilter: filter, limit: 100))
        XCTAssertEqual(Set(all), ["late.txt", "later.txt"])

        let capped = try await collect(ContentSearcher.matches(in: source(), text: "aurora", prefilter: filter, limit: 1))
        XCTAssertEqual(capped.count, 1, "the limit counts matches")

        let named = try await collect(ContentSearcher.matches(in: source(), text: "aurora",
                                                              prefilter: SearchQueryParser.parse("text:aurora later"),
                                                              limit: 100))
        XCTAssertEqual(named, ["later.txt"], "name criteria apply before a file is read")
    }

    /// Once the last permitted match is visible, the source can be idle for a
    /// long time. A later source error reveals a read past the limit without
    /// making the test depend on a timeout.
    func test_MatchesStage_StopsAtLimitWithoutRequestingAnotherCandidate() async throws {
        let target = try write("first.txt", encoded("aurora", .utf8))
        let (source, producer) = AsyncThrowingStream<FileItem, Error>.makeStream()
        producer.yield(fileItem(target))
        let hits = ContentSearcher.matches(in: source, text: "aurora", prefilter: SearchQueryParser.parse("text:aurora"),
                                           limit: 1, batchSize: 1)
        var iterator = hits.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?.name, "first.txt")
        producer.finish(throwing: CocoaError(.fileReadNoPermission))
        let next = try await iterator.next()
        XCTAssertNil(next)
    }

    /// A symbolic link to a matching file is no hit of its own. The
    /// stage holds links back until the end and drops those whose target is listed.
    /// A link to a file outside the candidates stays.
    func test_MatchesStage_DropsLinksToListedFiles() async throws {
        let target = try write("target.txt", encoded("the aurora", .utf8))
        let outsideFolder = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outsideFolder, withIntermediateDirectories: true)
        let outside = outsideFolder.appendingPathComponent("elsewhere.txt")
        try Data(encoded("aurora elsewhere", .utf8)).write(to: outside)
        let items = [try link("to-target.txt", to: target), fileItem(target),
                     try link("to-elsewhere.txt", to: outside)]
        let source = AsyncThrowingStream<FileItem, Error> { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
        let hits = try await collect(ContentSearcher.matches(in: source, text: "aurora",
                                                             prefilter: SearchQueryParser.parse("text:aurora"),
                                                             limit: 100, batchSize: 1))
        XCTAssertEqual(hits, ["target.txt", "to-elsewhere.txt"], "links come last, the duplicate is gone")
    }

    /// The flat filter's helper drops only links whose target is in the list. It
    /// touches no file and uses the paths it is given, because the panel calls it
    /// on the main thread. An unknown path counts as no duplicate.
    func test_WithoutLinksToListedFiles() throws {
        let target = try write("t.txt", encoded("x", .utf8))
        let other = try write("o.txt", encoded("x", .utf8))
        let toTarget = try link("l1.txt", to: target)
        let toOther = try link("l2.txt", to: other)
        let resolve: (FileItem) -> String? = { $0.url.resolvingSymlinksInPath().path }
        let kept = ContentSearcher.withoutLinksToListedFiles([toTarget, fileItem(target), toOther], canonicalPath: resolve)
        XCTAssertEqual(kept.map(\.name), ["t.txt", "l2.txt"])
        XCTAssertEqual(ContentSearcher.withoutLinksToListedFiles([toTarget], canonicalPath: resolve).map(\.name),
                       ["l1.txt"], "a link alone stays")
        XCTAssertEqual(ContentSearcher.withoutLinksToListedFiles([toTarget, fileItem(target)]) { _ in nil }.map(\.name),
                       ["l1.txt", "t.txt"], "without known paths nothing is dropped")
    }

    func test_FIFO_ReturnsFalseWithoutHanging() throws {
        let pipe = root.appendingPathComponent("named.txt")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertFalse(ContentSearcher.fileContains(pipe, text: "anything"))
    }

    func test_RTF_DoesNotMatchRawMarkup() throws {
        let attributed = NSAttributedString(string: "Visible body text")
        let rtf = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let url = root.appendingPathComponent("markup.rtf")
        try rtf.write(to: url)
        XCTAssertTrue(ContentSearcher.fileContains(url, text: "Visible body"))
        XCTAssertFalse(ContentSearcher.fileContains(url, text: "rtf1"),
                       "RTF control words must not leak through as text matches")
        XCTAssertFalse(ContentSearcher.fileContains(url, text: "fonttbl"))
    }

    func test_UTF16NonASCII_DoesNotFalseMatchASCII() {
        // U+4E2D ("中") encodes as [0x2D, 0x4E] in UTF-16LE and [0x4E, 0x2D] in UTF-16BE.
        // 0x4E is ASCII 'N'; folding it to 0x6E ('n') used to match "-n" and "n-".
        let data = Data([0x00] + [UInt8]("flag -n and n- option".utf8))
        XCTAssertFalse(ContentSearcher.dataContains(data, text: "中"))
        let actualUTF16 = Data([0x00] + encoded("中", .utf16LittleEndian))
        XCTAssertTrue(ContentSearcher.dataContains(actualUTF16, text: "中"))
    }

    func test_ZipReader_DistinguishesCompleteAndTruncatedEmptyDeflate() throws {
        // A zipfile-generated empty member (DEFLATE at level zero), including its directory.
        let encoded = "UEsDBBQAAAAIAAAAIVAAAAAABQAAAAAAAAAJAAAAZW1wdHkudHh0AQAA//9QSwECFAMUAAAACAAAACFQ"
            + "AAAAAAUAAAAAAAAACQAAAAAAAAAAAAAAgAEAAAAAZW1wdHkudHh0UEsFBgAAAAABAAEANwAAACwAAAAAAA=="
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        let entry = try XCTUnwrap(ZipReader.entries(in: data).first)
        XCTAssertEqual(try ZipReader.extract(entry, from: data, limit: 0), Data())
        let shortened = ZipReader.Entry(path: entry.path, method: entry.method,
                                        compressedSize: entry.compressedSize - 1, uncompressedSize: 0,
                                        localHeaderOffset: entry.localHeaderOffset)
        XCTAssertThrowsError(try ZipReader.extract(shortened, from: data, limit: 0)) {
            XCTAssertEqual($0 as? ZipReader.ZipError, .corrupt)
        }
    }

    func test_ZipReader_AcceptsCommonEmptyDeflateButNotPaddingOrOutput() throws {
        // The system ZIP may choose STORE for empty files. Exercise the local
        // record reader with the usual two-byte DEFLATE for an empty member.
        var header = Data([0x50, 0x4B, 0x03, 0x04])
        header.append(Data(repeating: 0, count: 26))
        func read(_ payload: [UInt8]) throws -> Data {
            let entry = ZipReader.Entry(path: "empty", method: 8, compressedSize: payload.count,
                                        uncompressedSize: 0, localHeaderOffset: 0)
            return try ZipReader.extract(entry, from: header + Data(payload), limit: 0)
        }
        XCTAssertEqual(try read([0x03, 0x00]), Data())
        XCTAssertThrowsError(try read([0x03, 0x00, 0x00]))
        XCTAssertThrowsError(try read([0x73, 0x04, 0x00])) // Compressed "A" is not an empty member.
        XCTAssertThrowsError(try read([]))
    }

    func test_ZipReader_StoredMismatch_OversizedDeflate_AndEOCDComment() throws {
        // Valid ZIP with a comment containing the EOCD signature PK\x05\x06.
        let validZip = try zip("commented.zip", ["note.txt": "hello world"], stored: false)
        var raw = try Data(contentsOf: validZip)
        let fakeSignature = Data([0x50, 0x4B, 0x05, 0x06, 0x00, 0x00])
        // Update EOCD comment length (last 2 bytes of the 22-byte EOCD).
        let commentLenOffset = raw.count - 2
        raw[commentLenOffset] = UInt8(fakeSignature.count & 0xFF)
        raw[commentLenOffset + 1] = UInt8((fakeSignature.count >> 8) & 0xFF)
        raw.append(fakeSignature)
        let entries = try ZipReader.entries(in: raw)
        let note = try XCTUnwrap(entries.first)
        XCTAssertEqual(try ZipReader.extract(note, from: raw, limit: 1024), Data("hello world".utf8))

        // Oversized DEFLATE stream: claim uncompressedSize is smaller than actual decompressed output.
        let truncatedEntry = ZipReader.Entry(
            path: note.path, method: 8, compressedSize: note.compressedSize,
            uncompressedSize: 5, localHeaderOffset: note.localHeaderOffset)
        XCTAssertThrowsError(try ZipReader.extract(truncatedEntry, from: raw, limit: 1024)) { error in
            XCTAssertEqual(error as? ZipReader.ZipError, .corrupt)
        }

        // Stored entry with compressedSize != uncompressedSize must be rejected before allocating.
        let storedZip = try zip("stored.zip", ["a.txt": "1234567890"], stored: true)
        let storedData = try Data(contentsOf: storedZip)
        let storedEntry = try XCTUnwrap(try ZipReader.entries(in: storedData).first)
        let mismatched = ZipReader.Entry(
            path: storedEntry.path, method: 0, compressedSize: storedEntry.compressedSize,
            uncompressedSize: 1, localHeaderOffset: storedEntry.localHeaderOffset)
        XCTAssertThrowsError(try ZipReader.extract(mismatched, from: storedData, limit: 2)) { error in
            XCTAssertEqual(error as? ZipReader.ZipError, .corrupt)
        }
    }
}
