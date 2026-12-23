import Darwin
import Foundation

/// A report is an independent, user-named file. Rendering uses the typed
/// projection of cited metadata, never a document URL or the excerpt text.
enum CopilotReportExport {
    static func write(_ report: CopilotDocumentReport, to url: URL) async throws {
        try await write(report, to: url, beforePublish: nil)
    }

    /// The hook models a concurrent filesystem change in the publication tests.
    static func write(_ report: CopilotDocumentReport, to url: URL, beforePublish: (@Sendable (URL) throws -> Void)?) async throws {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil, !url.hasDirectoryPath,
              !url.path.utf8.contains(0), !url.pathComponents.contains(".."), !url.pathComponents.contains("."),
              ["md", "docx", "xlsx"].contains(ext), CopilotParser.validFolderName(url.lastPathComponent) else {
            throw ExportFailure.invalid
        }
        let parent = url.deletingLastPathComponent()
        let directory = try CopilotDirectory(parent, expected: CopilotInventoryScanner.validate(parent).identity)
        try CopilotDirect.requireAvailable(url)
        try directory.checkExclusiveRename()
        let rows = try CopilotReportRow.resolve(report)
        let document = ReportDocument(question: report.question, rows: rows)
        let data: Data
        switch ext {
        case "md": data = Data(document.markdown().utf8)
        case "docx": data = try document.word()
        case "xlsx": data = try document.excel()
        default: throw ExportFailure.invalid
        }
        try Task.checkCancellation()
        try publish(data, to: url, in: directory, beforePublish: beforePublish)
    }

    /// Never publish a partial write or silently choose another name. Pin the
    /// directory and temporary file, and clean up only an entry we still own.
    private static func publish(_ data: Data, to url: URL, in directory: CopilotDirectory,
                                beforePublish: (@Sendable (URL) throws -> Void)?) throws {
        let handle = directory.descriptor
        let name = url.lastPathComponent
        let temp = ".sudocommander-report-" + UUID().uuidString
        let temporary = directory.url.appendingPathComponent(temp, isDirectory: false)
        try directory.check()
        let descriptor = openat(handle, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXFileSystemError(code: errno, message: name) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        var original = stat()
        guard fstat(descriptor, &original) == 0 else { throw ExportFailure.temporary(temporary.path) }
        func current() -> CopilotFileStamp? {
            var info = stat()
            guard fstatat(handle, temp, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
                  info.st_ino == original.st_ino, info.st_dev == original.st_dev else { return nil }
            return try? CopilotFileStamp(info)
        }
        do {
            try output.write(contentsOf: data)
            try output.synchronize()
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_size == data.count else { throw ExportFailure.incomplete }
            let ready = try CopilotFileStamp(info)
            try beforePublish?(temporary)
            guard try CopilotInventoryScanner.validate(directory.url).identity == directory.identity,
                  current() == ready else { throw CopilotAnalysisError.stale }
            try directory.renameExclusively(temp, from: directory, as: name)
        } catch {
            guard current() != nil, unlinkat(handle, temp, 0) == 0 else { throw ExportFailure.temporary(temporary.path) }
            throw error
        }
        guard let actual = try? CopilotFileStamp(url), actual.identity.device == original.st_dev,
              actual.identity.inode == original.st_ino, actual.size == data.count else { throw ExportFailure.incomplete }
    }
}

private enum ExportFailure: LocalizedError {
    case invalid, incomplete, size, temporary(String)

    var errorDescription: String? {
        switch self {
        case .invalid: return String(localized: "Choose a new local file with the extension .docx, .xlsx or .md.")
        case .incomplete: return String(localized: "The report could not be verified. Check the destination before trying again.")
        case .size: return String(localized: "This report exceeds the limits of the selected format.")
        case .temporary(let path):
            return String(localized: "A temporary item could not be verified or removed. Check “\(path)”.")
        }
    }
}

private struct ReportDocument {
    let question: String
    let rows: [CopilotReportRow]
    private let title = String(localized: "Document Report")
    private let questionTitle = String(localized: "Your Question")
    private let audience = String(localized: "Audience")
    private let objectives = String(localized: "Objectives")
    private let sources = String(localized: "Sources")

    private func reference(_ item: CopilotReportRow.Citation) -> String {
        "[\(item.id)]  \(item.name) · \(item.location)"
    }

    func markdown() -> String {
        var sections = ["# " + title, "## " + questionTitle, Self.escaped(question)]
        for (index, row) in rows.enumerated() {
            let item = row.finding
            sections.append("## \(index + 1). " + Self.escaped(item.title))
            sections.append(Self.escaped(item.summary))
            if !item.audience.isEmpty { sections += ["### " + audience, Self.escaped(item.audience)] }
            if !item.objectives.isEmpty { sections += ["### " + objectives, Self.escaped(item.objectives)] }
            sections += ["### " + sources, row.citations.map { "- " + Self.escaped(reference($0)) }.joined(separator: "\n")]
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// Keep model and user text literal. Break automatic URL recognition as
    /// well as link/image syntax, raw HTML, tables and heading delimiters.
    private static func escaped(_ value: String) -> String {
        var result = ""
        for scalar in clean(value).unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case ":": result += "&#58;"
            case "@": result += "&#64;"
            case "\n": result += "  \n"
            case "\\", "*", "_", "#", "!", "[", "]", "(", ")", "~", "|", "=", "+", "-", "$", "\u{60}":
                result += "\\" + String(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result.replacingOccurrences(of: #"(?i)\b(www)\."#, with: "$1&#46;", options: .regularExpression)
    }

    /// Keep Unicode and line breaks while excluding control characters that
    /// would corrupt XML or change the visual order of a filename.
    private static func clean(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var output = ""
        for scalar in normalized.unicodeScalars {
            switch scalar.value {
            case 9: output += "    "
            case 10: output += "\n"
            case 0...31, 127...159, 0x202A...0x202E, 0x2066...0x2069, 0xFFFE, 0xFFFF: output += "\u{FFFD}"
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    private static func xml(_ text: String) -> String {
        clean(text)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static let declaration = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
    private static let ns = "http://schemas.openxmlformats.org"
    private static let relations = ns + "/officeDocument/2006/relationships"

    private static func relationships(_ items: [(String, String)]) -> String {
        let list = items.enumerated().map { index, item in
            #"<Relationship Id="rId\#(index + 1)" Type="\#(relations)/\#(item.0)" Target="\#(item.1)"/>"#
        }
        return #"<Relationships xmlns="\#(ns)/package/2006/relationships">"# + list.joined() + "</Relationships>"
    }

    /// The part names and relationship targets are constants. No macros,
    /// external relationships, document properties or active fields.
    private static func package(_ main: String, parts: [(String, String, String)]) throws -> Data {
        var types = #"<Types xmlns="\#(ns)/package/2006/content-types">"#
        types += #"<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#
        types += #"<Default Extension="xml" ContentType="application/xml"/>"#
        for (path, type, _) in parts where !type.isEmpty {
            types += #"<Override PartName="/\#(path)" ContentType="application/vnd.openxmlformats-officedocument.\#(type)+xml"/>"#
        }
        types += "</Types>"
        var zip = ZipWriter()
        zip.addStored(path: "[Content_Types].xml", data: Data((declaration + types).utf8))
        zip.addStored(path: "_rels/.rels", data: Data((declaration + relationships([("officeDocument", main)])).utf8))
        for (path, _, xml) in parts {
            try Task.checkCancellation()
            guard xml.utf8.count <= 16_777_216 else { throw ExportFailure.size }
            zip.addStored(path: path, data: Data((declaration + xml).utf8))
        }
        return zip.finish()
    }
}

private extension ReportDocument {
    func word() throws -> Data {
        var body = paragraph(title, size: 44, color: "183752", bold: true, keep: true)
        body += paragraph(questionTitle, size: 21, color: "126D70", bold: true, keep: true)
        body += paragraph(question, size: 24, color: "183752")
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            let item = row.finding
            body += paragraph("\(index + 1).  " + item.title, size: 31, color: "183752", bold: true, keep: true, divider: true)
            body += paragraph(item.summary)
            if !item.audience.isEmpty {
                body += paragraph(audience, size: 21, color: "126D70", bold: true, keep: true)
                body += paragraph(item.audience)
            }
            if !item.objectives.isEmpty {
                body += paragraph(objectives, size: 21, color: "126D70", bold: true, keep: true)
                body += paragraph(item.objectives)
            }
            body += paragraph(sources, size: 21, color: "126D70", bold: true, keep: true)
            for citation in row.citations {
                body += paragraph(reference(citation), size: 19, color: "425E72")
            }
        }
        let doc = #"<w:document xmlns:w="\#(Self.ns)/wordprocessingml/2006/main"><w:body>"# + body
            + #"<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>"#
            + #"<w:pgMar w:top="1134" w:right="1247" w:bottom="1134" w:left="1247" w:header="567" w:footer="567" w:gutter="0"/>"#
            + "</w:sectPr></w:body></w:document>"
        let main = "word/document.xml"
        return try Self.package(main, parts: [(main, "wordprocessingml.document.main", doc)])
    }

    private func paragraph(_ value: String, size: Int = 22, color: String = "223849",
                           bold: Bool = false, keep: Bool = false, divider: Bool = false) -> String {
        var properties = keep ? "<w:keepNext/>" : ""
        if divider {
            properties += #"<w:pBdr><w:top w:val="single" w:sz="8" w:space="9" w:color="C4DADC"/></w:pBdr>"#
        }
        let before = divider ? 410 : (bold ? 160 : 10)
        properties += #"<w:spacing w:before="\#(before)" w:after="95" w:line="280" w:lineRule="auto"/>"#
        var font = #"<w:rFonts w:ascii="Arial" w:hAnsi="Arial"/>"#
        if bold { font += "<w:b/>" }
        font += #"<w:color w:val="\#(color)"/><w:sz w:val="\#(size)"/>"#
        let text = Self.xml(value).replacingOccurrences(of: "\n", with: #"</w:t><w:br/><w:t xml:space="preserve">"#)
        return "<w:p><w:pPr>\(properties)</w:pPr><w:r><w:rPr>\(font)</w:rPr>"
            + #"<w:t xml:space="preserve">\#(text)</w:t></w:r></w:p>"#
    }
}

private extension ReportDocument {
    static let spreadsheet = ns + "/spreadsheetml/2006/main"

    func excel() throws -> Data {
        let results = String(localized: "Findings")
        let columns = ["#", String(localized: "Title"), String(localized: "Summary"), audience, objectives, sources]
        let citations = [String(localized: "Source ID"), String(localized: "File Name"), String(localized: "Location")]
        var findings: [[String]] = [], references: [[String]] = []
        var seen = Set<Int>()
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            let item = row.finding
            let ids = row.citations.map { "[\($0.id)]" }.joined(separator: "  ")
            findings.append([String(index + 1), item.title, item.summary, item.audience, item.objectives, ids])
            for citation in row.citations where seen.insert(citation.id).inserted {
                references.append(["[\(citation.id)]", citation.name, citation.location])
            }
        }
        let workbook = #"<workbook xmlns="\#(Self.spreadsheet)" xmlns:r="\#(Self.relations)"><sheets>"#
            + #"<sheet name="\#(Self.xml(results))" sheetId="1" r:id="rId1"/>"#
            + #"<sheet name="\#(Self.xml(sources))" sheetId="2" r:id="rId2"/>"#
            + "</sheets></workbook>"
        let relationships = Self.relationships([("worksheet", "worksheets/sheet1.xml"),
                                                ("worksheet", "worksheets/sheet2.xml"), ("styles", "styles.xml")])
        let first = try worksheet(title: title, columns: columns, widths: [17, 30, 55, 28, 40, 20], data: findings, question: question)
        let second = try worksheet(title: sources, columns: citations, widths: [16, 48, 74], data: references)
        let main = "xl/workbook.xml"
        return try Self.package(main, parts: [
            (main, "spreadsheetml.sheet.main", workbook),
            ("xl/_rels/workbook.xml.rels", "", relationships),
            ("xl/worksheets/sheet1.xml", "spreadsheetml.worksheet", first),
            ("xl/worksheets/sheet2.xml", "spreadsheetml.worksheet", second),
            ("xl/styles.xml", "spreadsheetml.styles", Self.styles)
        ])
    }

    private func worksheet(title: String, columns: [String], widths: [Int],
                           data: [[String]], question: String? = nil) throws -> String {
        let last = columns.count == 6 ? "F" : "C"
        let header = question == nil ? 2 : 3
        let end = header + data.count
        var xml = #"<worksheet xmlns="\#(Self.spreadsheet)"><sheetViews><sheetView workbookViewId="0">"#
        xml += #"<pane ySplit="\#(header)" topLeftCell="A\#(header + 1)" activePane="bottomLeft" state="frozen"/>"#
        xml += "</sheetView></sheetViews><cols>"
        for (index, width) in widths.enumerated() {
            xml += #"<col min="\#(index + 1)" max="\#(index + 1)" width="\#(width)" customWidth="1"/>"#
        }
        xml += "</cols><sheetData>"
        xml += try sheetRow([title], at: 1, style: 1, height: 34)
        if let question {
            let height = max(32, Self.height(question, width: widths.dropFirst().reduce(0, +)))
            xml += try sheetRow([questionTitle, question], at: 2, style: 3, height: height)
        }
        xml += try sheetRow(columns, at: header, style: 2, height: 28)
        for (index, values) in data.enumerated() {
            let height = zip(values, widths).map { Self.height($0.0, width: $0.1) }.max() ?? 30
            xml += try sheetRow(values, at: header + index + 1, style: index.isMultiple(of: 2) ? 4 : 5, height: height)
        }
        xml += #"</sheetData><autoFilter ref="A\#(header):\#(last)\#(end)"/>"#
        xml += #"<mergeCells count="\#(header - 1)"><mergeCell ref="A1:\#(last)1"/>"#
        if question != nil { xml += #"<mergeCell ref="B2:\#(last)2"/>"# }
        return xml + "</mergeCells></worksheet>"
    }

    private static func height(_ value: String, width: Int) -> Int {
        let estimate = max(width * 4 / 5, 1)
        let lines = value.components(separatedBy: .newlines).reduce(0) { $0 + 1 + $1.utf16.count / estimate }
        return min(405, 14 + 17 * lines)
    }

    /// Literal inline strings with text formatting, including values starting
    /// with =, +, - or @. No formulas, cached formula results or hyperlinks.
    private func sheetRow(_ values: [String], at number: Int, style: Int, height: Int) throws -> String {
        var row = #"<row r="\#(number)" ht="\#(height)" customHeight="1">"#
        for (index, value) in values.enumerated() {
            let clean = Self.clean(value)
            guard clean.utf16.count <= 32_767 else { throw ExportFailure.size }
            let literal = clean.replacingOccurrences(of: #"_(?=[xX][0-9a-fA-F]{4}_)"#, with: "_x005F_", options: .regularExpression)
            let column = String(UnicodeScalar(UInt8(65 + index)))
            row += #"<c r="\#(column)\#(number)" s="\#(style)" t="inlineStr"><is>"#
                + #"<t xml:space="preserve">\#(Self.xml(literal))</t></is></c>"#
        }
        return row + "</row>"
    }

    private static var styles: String {
        var xml = #"<styleSheet xmlns="\#(spreadsheet)"><fonts count="3">"#
        xml += #"<font><sz val="11"/><color rgb="FF223849"/><name val="Arial"/></font>"#
        xml += #"<font><b/><sz val="15"/><color rgb="FFFFFFFF"/><name val="Arial"/></font>"#
        xml += #"<font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Arial"/></font></fonts>"#
        xml += #"<fills count="5"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>"#
        for color in ["FF183752", "FF126D70", "FFEBF3F7"] {
            xml += #"<fill><patternFill patternType="solid"><fgColor rgb="\#(color)"/><bgColor indexed="64"/></patternFill></fill>"#
        }
        xml += #"</fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"#
        xml += #"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#
        xml += #"<cellXfs count="6"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>"#
        for (font, fill) in [(1, 2), (2, 3), (0, 4), (0, 0), (0, 4)] {
            xml += #"<xf numFmtId="49" fontId="\#(font)" fillId="\#(fill)" borderId="0" xfId="0" quotePrefix="1" "#
                + #"applyNumberFormat="1" applyFont="1" applyFill="1" applyAlignment="1">"#
                + #"<alignment vertical="center" wrapText="1"/></xf>"#
        }
        return xml + #"</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>"#
    }
}
