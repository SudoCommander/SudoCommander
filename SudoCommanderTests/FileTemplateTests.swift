import XCTest
@testable import SudoCommander

final class FileTemplateTests: XCTestCase {

    // MARK: - ensureExtension

    func test_EnsureExtension_AppendsWhenMissing() {
        XCTAssertEqual(FileTemplate.ensureExtension("Notes", ext: "txt"), "Notes.txt")
    }

    func test_EnsureExtension_KeepsWhenPresent_CaseInsensitive() {
        XCTAssertEqual(FileTemplate.ensureExtension("Report.TXT", ext: "txt"), "Report.TXT")
        XCTAssertEqual(FileTemplate.ensureExtension("a.docx", ext: "docx"), "a.docx")
    }

    func test_EnsureExtension_DotInNameButDifferentExt_StillAppends() {
        XCTAssertEqual(FileTemplate.ensureExtension("v1.2", ext: "txt"), "v1.2.txt")
    }

    // MARK: - normalizedWebURL

    func test_NormalizedWebURL_AddsSchemeWhenMissing() {
        XCTAssertEqual(FileTemplate.normalizedWebURL("apple.com"), "https://apple.com")
    }

    func test_NormalizedWebURL_KeepsExistingScheme() {
        XCTAssertEqual(FileTemplate.normalizedWebURL("http://example.org/x"), "http://example.org/x")
    }

    func test_NormalizedWebURL_RejectsEmptyAndSchemeOnly() {
        XCTAssertNil(FileTemplate.normalizedWebURL(""))
        XCTAssertNil(FileTemplate.normalizedWebURL("   "))
        XCTAssertNil(FileTemplate.normalizedWebURL("https://"))
        XCTAssertNil(FileTemplate.normalizedWebURL("http://"))
    }

    func test_NormalizedWebURL_RejectsNonWebScheme() {
        XCTAssertNil(FileTemplate.normalizedWebURL("ftp://host/file"))
    }

    // MARK: - webLinkBaseName

    func test_WebLinkBaseName_StripsWww() {
        XCTAssertEqual(FileTemplate.webLinkBaseName(from: "https://www.apple.com"), "apple.com")
        XCTAssertEqual(FileTemplate.webLinkBaseName(from: "https://docs.google.com/x"), "docs.google.com")
    }

    // MARK: - Contents

    func test_TextContents_IsEmpty() throws {
        XCTAssertEqual(try FileTemplate.text.makeContents(), Data())
    }

    func test_GoogleDoc_IsJSONWithUrl() throws {
        let data = try FileTemplate.googleDoc.makeContents()
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["url"] as? String, "https://docs.new")
    }

    func test_Webloc_IsValidPlistWithURL() throws {
        let data = try FileTemplate.webLink.makeContents(url: "https://example.com")
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        XCTAssertEqual(plist?["URL"] as? String, "https://example.com")
    }

    // MARK: - .docx is a valid ZIP (via system unzip)

    func test_Docx_IsValidZipArchive_WithThreeParts() throws {
        let data = FileTemplate.minimalDocxData()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tpl-\(UUID().uuidString).docx")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // unzip -t: integrity/CRC check. Exit 0 = structurally valid.
        let test = Process()
        test.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        test.arguments = ["-t", tmp.path]
        let nullPipe = Pipe()
        test.standardOutput = nullPipe
        test.standardError = nullPipe
        try test.run()
        test.waitUntilExit()
        XCTAssertEqual(test.terminationStatus, 0, "unzip -t must confirm the .docx is intact")

        // The three mandatory OOXML parts must be present.
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        list.arguments = ["-l", tmp.path]
        let out = Pipe()
        list.standardOutput = out
        list.standardError = Pipe()
        try list.run()
        let listing = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        list.waitUntilExit()
        XCTAssertTrue(listing.contains("[Content_Types].xml"), listing)
        XCTAssertTrue(listing.contains("_rels/.rels"), listing)
        XCTAssertTrue(listing.contains("word/document.xml"), listing)
    }

    /// textutil, Apple's Word importer, must convert the generated .docx. So the
    /// OOXML is readable as a Word document, not only a valid ZIP.
    func test_Docx_ConvertsViaTextutil() throws {
        let data = FileTemplate.minimalDocxData()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tpl-\(UUID().uuidString).docx")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        convert.arguments = ["-convert", "txt", "-stdout", tmp.path]
        let sink = Pipe()
        convert.standardOutput = sink
        convert.standardError = sink
        try convert.run()
        convert.waitUntilExit()
        XCTAssertEqual(convert.terminationStatus, 0,
                       "textutil must be able to read the .docx as a Word document")
    }

    /// .webloc must be a plutil-lint-clean plist (Finder format).
    func test_Webloc_PassesPlutilLint() throws {
        let data = try FileTemplate.webLink.makeContents(url: "https://example.com")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tpl-\(UUID().uuidString).webloc")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lint = Process()
        lint.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        lint.arguments = ["-lint", tmp.path]
        let sink = Pipe()
        lint.standardOutput = sink
        lint.standardError = sink
        try lint.run()
        lint.waitUntilExit()
        XCTAssertEqual(lint.terminationStatus, 0)
    }

    // MARK: - ZipWriter CRC32 (reference values)

    func test_Crc32_KnownVectors() {
        XCTAssertEqual(ZipWriter.crc32(Data()), 0)
        // CRC-32 of "123456789" = 0xCBF43926 (standard test vector).
        XCTAssertEqual(ZipWriter.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    // MARK: - FileOperationService.createFile

    func test_CreateFile_WritesContents_AndReturnsURL() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let service = FileOperationService()
        let created = try service.createFile(named: "New Text File.txt", contents: Data("hello".utf8), in: dir)
        XCTAssertEqual(created.lastPathComponent, "New Text File.txt")
        XCTAssertEqual(try String(contentsOf: created, encoding: .utf8), "hello")
    }

    func test_CreateFile_ConflictFreeNaming() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let service = FileOperationService()
        let first = try service.createFile(named: "File.txt", contents: Data(), in: dir)
        let second = try service.createFile(named: "File.txt", contents: Data(), in: dir)
        XCTAssertEqual(first.lastPathComponent, "File.txt")
        XCTAssertEqual(second.lastPathComponent, "File 2.txt", "Collision → counter suffix appended")
    }

    /// "New ▸ Text File" keeps a typed text extension: "Notiz.md" must not become
    /// "Notiz.md.txt".
    func test_TextFileName_KeepsATypedTextExtension() {
        XCTAssertEqual(FileTemplate.text.fileName(for: "Notiz.md"), "Notiz.md")
        XCTAssertEqual(FileTemplate.text.fileName(for: "config.yaml"), "config.yaml")
        XCTAssertEqual(FileTemplate.text.fileName(for: "app.conf"), "app.conf", "unknown extensions stay")
        XCTAssertEqual(FileTemplate.text.fileName(for: "Notes"), "Notes.txt")
        XCTAssertEqual(FileTemplate.text.fileName(for: "v1.2"), "v1.2.txt", "a number is no extension")
        XCTAssertEqual(FileTemplate.text.fileName(for: "song.mp3"), "song.mp3.txt", "not a text format")
        XCTAssertEqual(FileTemplate.word.fileName(for: "Notiz.md"), "Notiz.md.docx", "other templates keep their format")
    }

    func test_NormalizedWebURL_AcceptsUppercaseScheme() {
        XCTAssertEqual(FileTemplate.normalizedWebURL("HTTPS://example.com/path"), "HTTPS://example.com/path")
        XCTAssertEqual(FileTemplate.normalizedWebURL("HTTP://example.com"), "HTTP://example.com")
        XCTAssertNil(FileTemplate.normalizedWebURL("FTP://example.com"))
    }
}
