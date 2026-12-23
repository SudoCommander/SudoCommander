import Foundation

/// Extract displayed text in document order. No Office app, macros, formula
/// evaluation, linked workbook, embedded object or external resource is used.
enum CopilotOfficeReader {
    typealias Package = CopilotOfficePackageReader

    static func read(_ data: Data, format: String, into output: CopilotReadBuffer) throws {
        let package = try Package(data, into: output)
        let main = try package.singleLink("", kind: "officeDocument")
        switch format {
        case "docx": try word(package, main: main ?? "word/document.xml")
        case "xlsx": try workbook(package, main: main ?? "xl/workbook.xml")
        case "pptx": try slides(package, main: main ?? "ppt/presentation.xml")
        default: throw CopilotReaderError.unsupported
        }
        try Task.checkCancellation()
    }

    private static func word(_ package: Package, main: String) throws {
        let settings = try package.singleLink(main, kind: "settings") ?? "word/settings.xml"
        if package.has(settings) {
            try package.visit(settings, root: "w:settings", capture: ["w:documentProtection", "w:writeProtection"]) { item in
                if !OfficeNode.off(item.wordAttribute("enforcement")) { throw CopilotReaderError.protected }
            }
        }
        let styles = try WordStyles(package, main: main)
        let output = package.output
        var section = ""
        var block = ""
        var first = 0
        var last = 0
        var paragraphs = 0
        var tables = 0
        func flush() {
            if block.isEmpty { return }
            let label = first == last ? String(localized: "Paragraph \(first)") : String(localized: "Paragraphs \(first)–\(last)")
            output.add(label + section, block)
            block = ""
        }
        try package.visit(main, root: "w:document", capture: ["w:p", "w:tbl", "w:altChunk"]) { item in
            if output.full { output.truncated(); return }
            if item.name == "w:altChunk" { output.objectsSkipped(); return }
            if item.name == "w:tbl" {
                flush()
                tables += 1
                try table(item, number: tables, section: section, styles: styles, output: output)
                return
            }
            paragraphs += 1
            let paragraph = try styles.paragraph(item, output: output)
            if paragraph.isEmpty { return }
            let heading = styles.heading(item)
            if heading || block.utf16.count + paragraph.utf16.count > 1_600 { flush() }
            // Keep editable text out of references, including the heading of a later table.
            if heading { section = " · " + String(localized: "Heading at paragraph \(paragraphs)") }
            if block.isEmpty { first = paragraphs } else { block += "\n" }
            last = paragraphs
            block += paragraph
        }
        flush()
    }

    private static func table(_ table: OfficeNode, number: Int, section: String,
                              styles: WordStyles, output: CopilotReadBuffer) throws {
        let style = table.child("w:tblPr")?.wordValue("tblStyle") ?? ""
        if styles.hidden.contains(style) { output.omitted(); return }
        var index = 0
        for row in table.children where row.name == "w:tr" {
            try Task.checkCancellation()
            if output.full { output.truncated(); return }
            index += 1
            if let properties = row.child("w:trPr"), properties.enabled("w:hidden") || properties.child("w:del") != nil {
                output.omitted()
                continue
            }
            var cells: [String] = []
            var position = 0
            for cell in row.children where cell.name == "w:tc" {
                position += 1
                if cell.child("w:tbl") != nil { output.objectsSkipped() }
                let values = try cell.children.filter { $0.name == "w:p" }.map { try styles.paragraph($0, output: output) }
                let value = values.filter { !$0.isEmpty }.joined(separator: " / ")
                if !value.isEmpty { cells.append(String(localized: "Cell \(position) = \(value)")) }
            }
            let location = String(localized: "Table \(number) · Row \(index)") + section
            if !cells.isEmpty { output.add(location, cells.joined(separator: " | ")) }
        }
    }

    private static func workbook(_ package: Package, main: String) throws {
        let output = package.output
        let paths = try package.links(main, kind: "worksheet")
        let suppressed = try suppressedStyles(package, main: main)
        output.warn(String(localized: "Stored cell values can differ from what the spreadsheet displays."))
        let strings = try package.singleLink(main, kind: "sharedStrings") ?? "xl/sharedStrings.xml"
        var shared: [String] = []
        if package.has(strings) {
            try package.visit(strings, root: "x:sst", capture: ["x:si"]) { item in
                guard shared.count < 100_000 else { throw CopilotReaderError.complexity }
                shared.append(try item.cellText().trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        var tabs: [(name: String, path: String)] = []
        try package.visit(main, root: "x:workbook", capture: ["x:sheet", "x:workbookProtection"]) { item in
            if item.name == "x:workbookProtection" { throw CopilotReaderError.protected }
            if (item.attributes["state"] ?? "visible") != "visible" { output.omitted(); return }
            let name = try CopilotReadBuffer.label(item.required("name"))
            guard let path = paths[try item.relationshipID()], !name.isEmpty else {
                output.warn(String(localized: "A sheet without a readable worksheet was skipped."))
                return
            }
            guard tabs.count < 8_192 else { throw CopilotReaderError.complexity }
            tabs.append((name, path))
        }
        var seen = Set<String>()
        for tab in tabs {
            if output.full { output.truncated(); return }
            guard seen.insert(tab.path.lowercased()).inserted else { throw CopilotReaderError.office }
            let sheet = Worksheet(name: tab.name, shared: shared, suppressed: suppressed, output: output)
            let parts: Set<String> = ["x:col", "x:row", "x:sheetFormatPr", "x:sheetProtection", "x:drawing"]
            try package.visit(tab.path, root: "x:worksheet", capture: parts) { try sheet.read($0) }
        }
    }

    // Excel's custom number format ";;;" hides values without marking the
    // row/column hidden. Treat empty format sections conservatively. Never
    // evaluate expressions in number formats or conditional formatting.
    private static func suppressedStyles(_ package: Package, main: String) throws -> Set<Int> {
        let path = try package.singleLink(main, kind: "styles") ?? "xl/styles.xml"
        guard package.has(path) else { return [] }
        var invisible = Set<Int>()
        var formats = [Int]()
        try package.visit(path, root: "x:styleSheet", capture: ["x:numFmt", "x:cellXfs"]) { item in
            if item.name == "x:cellXfs" {
                for style in item.children where style.name == "x:xf" {
                    guard let id = Int(style.attributes["numFmtId"] ?? "0") else { throw CopilotReaderError.office }
                    formats.append(id)
                }
                return
            }
            guard let id = Int(try item.required("numFmtId")) else { throw CopilotReaderError.office }
            let code = (item.attributes["formatCode"] ?? "").filter { !$0.isWhitespace && $0 != "\"" }
            if code.isEmpty || code.contains(";;") || code.hasPrefix(";") || code.hasSuffix(";") {
                invisible.insert(id)
            }
        }
        return Set(formats.indices.filter { invisible.contains(formats[$0]) })
    }

    private static func slides(_ package: Package, main: String) throws {
        let paths = try package.links(main, kind: "slide")
        var slides = [String]()
        var seen = Set<String>()
        try package.visit(main, root: "p:presentation", capture: ["p:sldIdLst", "p:modifyVerifier"]) { item in
            if item.name == "p:modifyVerifier" { throw CopilotReaderError.protected }
            for slide in item.children where slide.name == "p:sldId" {
                guard let path = paths[try slide.relationshipID()], seen.insert(path.lowercased()).inserted else {
                    throw CopilotReaderError.office
                }
                slides.append(path)
            }
        }
        for (index, path) in slides.enumerated() {
            if package.output.full { package.output.truncated(); return }
            let number = index + 1
            let visible = try drawing(package, path: path, root: "p:sld", location: String(localized: "Slide \(number)"))
            if visible, let notes = try package.singleLink(path, kind: "notesSlide") {
                _ = try drawing(package, path: notes, root: "p:notes", location: String(localized: "Slide \(number) · Notes"))
            }
        }
    }

    private static func drawing(_ package: Package, path: String, root: String, location: String) throws -> Bool {
        let output = package.output
        var visible = true
        try package.visit(path, root: root, capture: [root]) { page in
            if OfficeNode.off(page.attributes["show"]) {
                visible = false
                output.omitted()
                return
            }
            var text = ""
            try drawText(page, text: &text, insideShape: false, output: output)
            if !text.isEmpty { output.add(location, text) }
        }
        return visible
    }

    private static func drawText(_ item: OfficeNode, text: inout String, insideShape: Bool, output: CopilotReadBuffer) throws {
        try Task.checkCancellation()
        if ["mc:AlternateContent", "p:pic", "p:oleObj"].contains(item.name) { output.objectsSkipped(); return }
        for metadata in item.children where metadata.name.hasPrefix("p:nv") {
            if let hidden = metadata.child("p:cNvPr")?.attributes["hidden"], !OfficeNode.off(hidden) {
                output.omitted()
                return
            }
            if let type = metadata.child("p:nvPr")?.child("p:ph")?.attributes["type"],
               ["sldNum", "dt", "hdr", "ftr", "sldImg"].contains(type) { return }
        }
        if insideShape && item.name == "a:p" {
            for run in item.children {
                if run.name == "a:br" { text += "\n" }
                if run.name == "a:r" || run.name == "a:fld" { text += run.child("a:t")?.text ?? "" }
                guard text.utf16.count <= 100_000 else { throw CopilotReaderError.complexity }
            }
            text += "\n"
            return
        }
        let inside = insideShape || item.name == "p:sp" || item.name == "a:tbl"
        for child in item.children { try drawText(child, text: &text, insideShape: inside, output: output) }
    }
}

private struct WordStyles {
    var hidden = Set<String>()
    private var headings = Set<String>()
    private var hiddenByDefault = false

    init(_ package: CopilotOfficePackageReader, main: String) throws {
        let file = try package.singleLink(main, kind: "styles") ?? "word/styles.xml"
        guard package.has(file) else { return }
        var parents = [String: String]()
        var defaults = Set<String>()
        var invisible = Set<String>()
        var titles = Set<String>()
        var defaultHidden = false
        try package.visit(file, root: "w:styles", capture: ["w:style", "w:docDefaults"]) { style in
            if style.name == "w:docDefaults" {
                defaultHidden = style.child("w:rPrDefault")?.child("w:rPr")?.hiddenRun == true
                return
            }
            guard let id = style.wordAttribute("styleId")?.lowercased(), !id.isEmpty else { return }
            if let flag = style.wordAttribute("default"), !OfficeNode.off(flag) { defaults.insert(id) }
            let base = style.wordValue("basedOn")
            if !base.isEmpty { parents[id] = base }
            if style.child("w:rPr")?.hiddenRun == true { invisible.insert(id) }
            if Self.headingName(style.wordValue("name")) || style.child("w:pPr")?.outline == true { titles.insert(id) }
        }
        for id in parents.keys {
            var next = id
            var depth = 0
            while let base = parents[next] {
                depth += 1
                guard depth <= 64 else { throw CopilotReaderError.complexity }
                if invisible.contains(base) { invisible.insert(id) }
                if titles.contains(base) { titles.insert(id) }
                next = base
            }
        }
        hidden = invisible
        headings = titles
        hiddenByDefault = defaultHidden || !defaults.isDisjoint(with: hidden)
    }

    private static func headingName(_ name: String) -> Bool {
        name.hasPrefix("heading") || name.hasPrefix("überschrift") || name.hasPrefix("berschrift")
    }

    func heading(_ item: OfficeNode) -> Bool {
        let properties = item.child("w:pPr")
        let style = properties?.wordValue("pStyle") ?? ""
        return headings.contains(style) || Self.headingName(style) || properties?.outline == true
    }

    func paragraph(_ item: OfficeNode, output: CopilotReadBuffer) throws -> String {
        let properties = item.child("w:pPr")
        if hiddenByDefault || hidden.contains(properties?.wordValue("pStyle") ?? "") || properties?.child("w:rPr")?.hiddenRun == true {
            output.omitted()
            return ""
        }
        var text = ""
        try appendRuns(item, into: &text, output: output)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func appendRuns(_ item: OfficeNode, into text: inout String, output: CopilotReadBuffer) throws {
        for child in item.children {
            if ["w:del", "w:moveFrom"].contains(child.name) { output.omitted(); continue }
            if child.name == "mc:AlternateContent" { output.objectsSkipped(); continue }
            if child.name != "w:r" {
                try appendRuns(child, into: &text, output: output)
                continue
            }
            let properties = child.child("w:rPr")
            if properties?.hiddenRun == true || hidden.contains(properties?.wordValue("rStyle") ?? "") {
                output.omitted()
                continue
            }
            for run in child.children {
                switch run.name {
                case "w:t": text += run.text
                case "w:tab": text += "\t"
                case "w:br", "w:cr": text += "\n"
                case "w:noBreakHyphen": text += "‑"
                case "w:drawing", "w:pict", "w:object": output.objectsSkipped()
                default: break
                }
                guard text.utf16.count <= 100_000 else { throw CopilotReaderError.complexity }
            }
        }
    }
}

private extension OfficeNode {
    func wordValue(_ name: String) -> String { child("w:" + name)?.wordAttribute("val")?.lowercased() ?? "" }

    func enabled(_ name: String) -> Bool {
        guard let property = child(name) else { return false }
        return !Self.off(property.wordAttribute("val"))
    }

    var outline: Bool {
        guard let level = Int(wordValue("outlineLvl")) else { return false }
        return (0...8).contains(level)
    }

    var hiddenRun: Bool { enabled("w:vanish") || enabled("w:webHidden") || enabled("w:specVanish") }

    func cellText() throws -> String {
        var value = ""
        for part in children {
            if part.name == "x:t" { value += part.decodedCellText }
            if part.name == "x:r" { value += part.child("x:t")?.decodedCellText ?? "" }
            guard value.utf16.count <= 100_000 else { throw CopilotReaderError.complexity }
        }
        return value
    }

    /// Decode each spreadsheet text run once. For example, _x005F_x0041_
    /// represents the literal _x0041_. CopilotReadBuffer filters controls later.
    private var decodedCellText: String {
        guard text.utf8.contains(0x5F) else { return text }
        let units = Array(text.utf16)
        var decoded = [UInt16]()
        decoded.reserveCapacity(units.count)
        var index = 0
        while index < units.count {
            if units[index] == 0x5F, index + 6 < units.count, units[index + 6] == 0x5F,
               units[index + 1] == 0x78 || units[index + 1] == 0x58,
               let code = Self.hexUnit(units[(index + 2)..<(index + 6)]) {
                decoded.append(code)
                index += 7
            } else {
                decoded.append(units[index])
                index += 1
            }
        }
        return String(decoding: decoded, as: UTF16.self)
    }

    private static func hexUnit(_ digits: ArraySlice<UInt16>) -> UInt16? {
        var value: UInt16 = 0
        for digit in digits {
            value <<= 4
            switch digit {
            case 48...57: value += digit - 48
            case 65...70: value += digit - 65 + 10
            case 97...102: value += digit - 97 + 10
            default: return nil
            }
        }
        return value
    }
}

extension CopilotReadBuffer {
    func objectsSkipped() {
        warn(String(localized: "Some embedded objects or unsupported document elements were skipped."))
    }
}

private final class Worksheet {
    private let name: String
    private let shared: [String]
    private let output: CopilotReadBuffer
    private let suppressed: Set<Int>
    private var previous = 0
    private var hidden: [Int] = []
    private var defaultHidden = false
    private var formulas = false

    init(name: String, shared: [String], suppressed: Set<Int>, output: CopilotReadBuffer) {
        self.suppressed = suppressed
        self.name = name
        self.shared = shared
        self.output = output
    }

    func read(_ item: OfficeNode) throws {
        if item.name == "x:sheetProtection" { throw CopilotReaderError.protected }
        if item.name == "x:drawing" { output.objectsSkipped(); return }
        if item.name == "x:sheetFormatPr" {
            guard previous == 0 else { throw CopilotReaderError.office }
            defaultHidden = item.attributes["zeroHeight"].map { !OfficeNode.off($0) } ?? false
            return
        }
        if item.name == "x:col" {
            guard previous == 0 else { throw CopilotReaderError.office }
            if invisible(item, dimension: "width") || isSuppressed(item.attributes["style"]) {
                let first = try positive(item.required("min"), limit: 16_384)
                let last = try positive(item.required("max"), limit: 16_384)
                guard first <= last else { throw CopilotReaderError.office }
                if hidden.isEmpty { hidden = [Int](repeating: 0, count: 16_386) }
                hidden[first] += 1
                hidden[last + 1] -= 1
                output.omitted()
            }
            return
        }
        if output.full { output.truncated(); return }
        if previous == 0 && !hidden.isEmpty {
            for index in 1..<hidden.count { hidden[index] += hidden[index - 1] }
        }
        try readRow(item)
    }

    private func isSuppressed(_ style: String?) -> Bool {
        guard let id = Int(style ?? "0") else { return true }
        return suppressed.contains(id)
    }

    private func invisible(_ item: OfficeNode, dimension: String) -> Bool {
        if let flag = item.attributes["hidden"], !OfficeNode.off(flag) { return true }
        return item.attributes[dimension].flatMap(Double.init) == 0
    }

    private func readRow(_ row: OfficeNode) throws {
        var number = try row.attributes["r"].map { try positive($0, limit: 1_048_576) } ?? (previous + 1)
        let skip = invisible(row, dimension: "ht") || isSuppressed(row.attributes["s"])
            || (defaultHidden && row.attributes["hidden"] == nil && row.attributes["ht"] == nil)
        if skip { output.omitted() }
        var first = ""
        var last = ""
        var line = ""
        var column = 0
        for cell in row.children where cell.name == "x:c" {
            if let address = cell.attributes["r"] {
                let coordinate = try parse(address)
                if column == 0 && row.attributes["r"] == nil { number = coordinate.row }
                guard coordinate.row == number, coordinate.column > column else { throw CopilotReaderError.office }
                column = coordinate.column
            } else {
                column += 1
                guard column <= 16_384 else { throw CopilotReaderError.office }
            }
            if skip || (!hidden.isEmpty && hidden[column] > 0) { continue }
            if isSuppressed(cell.attributes["s"]) { output.omitted(); continue }
            let value = try value(cell).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            let address = columnName(column) + String(number)
            if first.isEmpty { first = address }
            if !line.isEmpty { line += " | " }
            last = address
            line += address + " = " + value
            guard line.utf16.count <= 100_000 else { throw CopilotReaderError.complexity }
        }
        guard number > previous, number <= 1_048_576 else { throw CopilotReaderError.office }
        previous = number
        if !line.isEmpty {
            let range = first == last ? first : first + "–" + last
            output.add(String(localized: "Sheet “\(name)” · \(range)"), line)
        }
    }

    private func value(_ cell: OfficeNode) throws -> String {
        let raw = cell.child("x:v")?.text ?? ""
        if cell.child("x:f") != nil {
            if !formulas {
                output.warn(String(localized: "Only stored formula results were read. They may be missing or out of date."))
                formulas = true
            }
            if raw.isEmpty || cell.attributes["t"] == "inlineStr" { return "" }
        }
        switch cell.attributes["t"] {
        case "inlineStr": return try cell.child("x:is")?.cellText() ?? ""
        case "s":
            guard let index = Int(raw), shared.indices.contains(index) else { throw CopilotReaderError.office }
            return shared[index]
        case "b": return raw == "1" ? "TRUE" : raw == "0" ? "FALSE" : raw
        default: return raw
        }
    }

    private func positive(_ value: String, limit: Int) throws -> Int {
        guard let number = Int(value), number > 0, number <= limit else { throw CopilotReaderError.office }
        return number
    }

    private func parse(_ address: String) throws -> (row: Int, column: Int) {
        guard address.utf8.count <= 10 else { throw CopilotReaderError.office }
        let letters = address.utf8.prefix { (65...90).contains($0) || (97...122).contains($0) }
        guard !letters.isEmpty, letters.count <= 3 else { throw CopilotReaderError.office }
        let column = letters.reduce(0) { $0 * 26 + Int($1 & 31) }
        guard column <= 16_384 else { throw CopilotReaderError.office }
        return (try positive(String(address.dropFirst(letters.count)), limit: 1_048_576), column)
    }

    private func columnName(_ column: Int) -> String {
        let prefix = column > 26 ? columnName((column - 1) / 26) : ""
        return prefix + String(Unicode.Scalar(UInt8((column - 1) % 26 + 65)))
    }
}
