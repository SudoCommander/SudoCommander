import Foundation
import zlib

/// Read specific XML parts directly from a bounded ZIP snapshot. Relationship
/// targets are keys in this dictionary, never file paths or URLs to open.
final class CopilotOfficePackageReader {
    private struct Part {
        let entry: ZipReader.Entry
        let crc: UInt32
    }

    private let data: Data
    private let parts: [String: Part]
    private var bytesLeft = 40 * 1_024 * 1_024
    private var nodesLeft = 1_000_000
    let output: CopilotReadBuffer

    init(_ data: Data, into output: CopilotReadBuffer) throws {
        self.data = data
        self.output = output
        parts = try Self.index(data)
        if has("[Content_Types].xml") {
            try visit("[Content_Types].xml", root: "ct:Types", capture: ["ct:Override", "ct:Default"]) { item in
                let type = item.attributes["ContentType"]?.lowercased() ?? ""
                if type.contains("macroenabled") || type.contains("vbaproject") { throw CopilotReaderError.office }
            }
        }
    }

    func has(_ path: String) -> Bool { parts[path.lowercased()] != nil }

    private static func index(_ data: Data) throws -> [String: Part] {
        let invalid = CopilotReaderError.office
        guard data.count >= 22, data.zip32(0) == 0x04034B50 else { throw invalid }
        let lower = max(0, data.count - 22 - 65_535)
        let end = stride(from: data.count - 22, through: lower, by: -1).first {
            data.zip32($0) == 0x06054B50 && $0 + 22 + data.zip16($0 + 20) == data.count
        }
        guard let end, data.zip32(end + 4) == 0, data.zip16(end + 8) == data.zip16(end + 10) else { throw invalid }
        guard data.zip16(end + 10) <= 8_192, data.zip32(end + 12) <= 4 * 1_024 * 1_024 else {
            throw CopilotReaderError.complexity
        }
        let start = data.zip32(end + 16)
        guard start + data.zip32(end + 12) == end else { throw invalid }
        var offset = start
        var parts = [String: Part]()
        var ranges: [Range<Int>] = []
        guard let entries = try? ZipReader.entries(in: data) else { throw invalid }
        for entry in entries {
            try Task.checkCancellation()
            guard offset + 46 <= end, data.zip16(offset + 34) == 0 else { throw invalid }
            let flags = data.zip16(offset + 8)
            let header = entry.localHeaderOffset
            let length = data.zip16(offset + 28)
            let limit = header + 30 + length
            guard flags & ~0x080E == 0, [0, 8].contains(entry.method), length > 0, length <= 1_024,
                  offset + 46 + length <= end, limit <= start, data.zip32(header) == 0x04034B50,
                  data.zip16(header + 6) == flags, data.zip16(header + 8) == entry.method,
                  data.zip16(header + 26) == length, data[(header + 30)..<limit].elementsEqual(entry.path.utf8),
                  data[(offset + 46)..<(offset + 46 + length)].elementsEqual(entry.path.utf8) else { throw invalid }
            let finish = limit + data.zip16(header + 28) + entry.compressedSize
            guard finish <= start else { throw invalid }
            ranges.append(header..<finish)
            let path = entry.path.lowercased()
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"), !path.utf8.contains(0),
                  !components.contains(".."), !components.contains("."), !components.dropLast().contains(""),
                  !path.hasSuffix("/vbaproject.bin"), !["vbaproject.bin", "encryptedpackage", "encryptioninfo"].contains(path),
                  parts[path] == nil else { throw invalid }
            parts[path] = Part(entry: entry, crc: UInt32(data.zip32(offset + 16)))
            offset += 46 + length + data.zip16(offset + 30) + data.zip16(offset + 32)
        }
        guard offset == end else { throw invalid }
        var previous = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound >= previous else { throw invalid }
            previous = range.upperBound
        }
        return parts
    }

    private func xml(_ path: String) throws -> Data {
        try Task.checkCancellation()
        guard let part = parts[path.lowercased()] else { throw CopilotReaderError.office }
        let limit = min(12 * 1_024 * 1_024, bytesLeft)
        guard part.entry.uncompressedSize <= limit else { throw CopilotReaderError.complexity }
        guard let xml = try? ZipReader.extract(part.entry, from: data, limit: limit) else { throw CopilotReaderError.office }
        bytesLeft -= xml.count
        let checksum = xml.withUnsafeBytes { bytes in
            zlib.crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))
        }
        // Accept UTF-8 only. Reject DTDs before creating XMLParser, including
        // internal entity declarations. NULs exclude UTF-16/32 auto-detection.
        guard checksum == part.crc, !xml.contains(0), String(data: xml, encoding: .utf8) != nil,
              xml.range(of: Data("<!DOCTYPE".utf8)) == nil, xml.range(of: Data("<!ENTITY".utf8)) == nil
        else { throw CopilotReaderError.office }
        let prefix = xml.starts(with: [0xEF, 0xBB, 0xBF]) ? xml.dropFirst(3) : xml[...]
        if prefix.starts(with: "<?xml".utf8) {
            guard let stop = prefix.prefix(512).firstIndex(of: 62) else { throw CopilotReaderError.office }
            guard let declaration = String(bytes: prefix[..<stop], encoding: .utf8)?.lowercased() else { throw CopilotReaderError.office }
            guard !declaration.contains("encoding")
                || declaration.range(of: #"encoding\s*=\s*["']utf-?8["']"#, options: .regularExpression) != nil else {
                throw CopilotReaderError.office
            }
        }
        return xml
    }

    func visit(_ path: String, root: String, capture: Set<String>, _ receive: @escaping (OfficeNode) throws -> Void) throws {
        let parser = XMLParser(data: try xml(path))
        let visitor = OfficeXMLVisitor(root: root, capture: capture, output: output, receive: receive)
        visitor.consume = {
            self.nodesLeft -= 1
            if self.nodesLeft < 0 { throw CopilotReaderError.complexity }
        }
        parser.delegate = visitor
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let success = parser.parse()
        try Task.checkCancellation()
        if let error = visitor.failure { throw error }
        guard success, parser.parserError == nil, visitor.complete else { throw CopilotReaderError.office }
    }

    func singleLink(_ owner: String, kind: String) throws -> String? {
        let links = try links(owner, kind: kind)
        guard links.count <= 1 else { throw CopilotReaderError.office }
        return links.values.first
    }

    func links(_ owner: String, kind: String) throws -> [String: String] {
        let folder = owner.split(separator: "/").dropLast().map(String.init)
        let file = owner.split(separator: "/").last.map(String.init) ?? ""
        let path = (folder + ["_rels", file + ".rels"]).joined(separator: "/")
        if !has(path) { return [:] }
        var result = [String: String]()
        try visit(path, root: "rel:Relationships", capture: ["rel:Relationship"]) { node in
            let type = node.attributes["Type"]
            guard type == "http://schemas.openxmlformats.org/officeDocument/2006/relationships/" + kind
                    || type == "http://purl.oclc.org/ooxml/officeDocument/relationships/" + kind else { return }
            let id = try node.required("Id")
            guard result[id] == nil, (node.attributes["TargetMode"] ?? "Internal") == "Internal" else {
                throw CopilotReaderError.office
            }
            result[id] = try Self.resolve(node.required("Target"), from: folder)
        }
        return result
    }

    private static func resolve(_ target: String, from folder: [String]) throws -> String {
        guard target.utf8.count <= 1_024, !target.hasPrefix("//") else { throw CopilotReaderError.office }
        var parts = target.hasPrefix("/") ? [] : folder
        let relative = target.hasPrefix("/") ? target.dropFirst() : target[...]
        for piece in relative.split(separator: "/", omittingEmptySubsequences: false) {
            if piece == "." { continue }
            if piece == "..", !parts.isEmpty { parts.removeLast(); continue }
            guard let name = String(piece).removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
                  !name.contains(where: { "/\\:#?\0".contains($0) }) else { throw CopilotReaderError.office }
            parts.append(name)
        }
        let path = parts.joined(separator: "/")
        guard path.lowercased().hasSuffix(".xml"), path.utf8.count <= 1_024 else { throw CopilotReaderError.office }
        return path
    }
}

private extension Data {
    func zip16(_ position: Int) -> Int { Int(self[position]) | Int(self[position + 1]) << 8 }
    func zip32(_ position: Int) -> Int { zip16(position) | zip16(position + 2) << 16 }
}

/// No reference to the parent: a completed fragment can be freed immediately.
final class OfficeNode {
    let name: String
    let attributes: [String: String]
    var children = [OfficeNode]()
    var text = ""

    init(_ name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func child(_ name: String) -> OfficeNode? { children.first { $0.name == name } }

    func required(_ attribute: String) throws -> String {
        guard let value = attributes[attribute], !value.isEmpty else { throw CopilotReaderError.office }
        return value
    }

    func relationshipID() throws -> String {
        let keys = attributes.keys.filter { $0.hasSuffix(":id") }
        guard keys.count == 1, let key = keys.first else { throw CopilotReaderError.office }
        return try required(key)
    }

    func wordAttribute(_ name: String) -> String? {
        attributes["w:" + name] ?? attributes[name] ?? attributes.first { $0.key.hasSuffix(":" + name) }?.value
    }

    static func off(_ value: String?) -> Bool { ["false", "0", "off"].contains(value?.lowercased() ?? "") }
}

/// SAX delegate retaining only one requested fragment (paragraph, row, slide…)
/// at a time. Every element, even those skipped, consumes the document budget.
private final class OfficeXMLVisitor: NSObject, XMLParserDelegate {
    private let root: String
    private let capture: Set<String>
    private let receive: (OfficeNode) throws -> Void
    private let output: CopilotReadBuffer
    private var stack: [OfficeNode] = []
    private var depth = 0
    private var fragmentNodes = 0
    private var skipDepth = 0
    var consume: (() throws -> Void)?
    private(set) var failure: Error?
    private(set) var complete = false

    private static let namespaces = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main": "w",
        "http://purl.oclc.org/ooxml/wordprocessingml/main": "w",
        "http://schemas.openxmlformats.org/spreadsheetml/2006/main": "x",
        "http://purl.oclc.org/ooxml/spreadsheetml/main": "x",
        "http://schemas.openxmlformats.org/presentationml/2006/main": "p",
        "http://purl.oclc.org/ooxml/presentationml/main": "p",
        "http://schemas.openxmlformats.org/drawingml/2006/main": "a",
        "http://purl.oclc.org/ooxml/drawingml/main": "a",
        "http://schemas.openxmlformats.org/package/2006/relationships": "rel",
        "http://schemas.openxmlformats.org/package/2006/content-types": "ct",
        "http://schemas.openxmlformats.org/markup-compatibility/2006": "mc"
    ]

    init(root: String, capture: Set<String>, output: CopilotReadBuffer, receive: @escaping (OfficeNode) throws -> Void) {
        self.output = output
        self.root = root
        self.capture = capture
        self.receive = receive
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        do {
            try Task.checkCancellation()
            try consume?()
            depth += 1
            guard depth <= 80, attributeDict.count <= 128 else { throw CopilotReaderError.complexity }
            let name = (Self.namespaces[namespaceURI ?? ""] ?? "?") + ":" + elementName
            if depth == 1 && name != root { throw CopilotReaderError.office }
            if skipDepth > 0 { return }
            if stack.isEmpty, ["w:del", "w:moveFrom", "mc:AlternateContent"].contains(name) {
                if name == "mc:AlternateContent" { output.objectsSkipped() } else { output.omitted() }
                skipDepth = depth
                return
            }
            guard !stack.isEmpty || capture.contains(name) else { return }
            fragmentNodes += 1
            guard fragmentNodes <= 80_000 else { throw CopilotReaderError.complexity }
            let node = OfficeNode(name, attributes: attributeDict)
            stack.last?.children.append(node)
            stack.append(node)
        } catch { abort(parser, error) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last, ["w:t", "x:v", "x:t", "a:t"].contains(node.name) else { return }
        node.text += string
        if node.text.utf16.count > 100_000 { abort(parser, CopilotReaderError.complexity) }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let text = String(data: CDATABlock, encoding: .utf8) else { abort(parser, CopilotReaderError.office); return }
        self.parser(parser, foundCharacters: text)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { depth -= 1 }
        if depth == 1 { complete = true }
        if skipDepth > 0 {
            if skipDepth == depth { skipDepth = 0 }
            return
        }
        guard let node = stack.popLast(), stack.isEmpty else { return }
        fragmentNodes = 0
        do { try receive(node) } catch { abort(parser, error) }
    }

    private func abort(_ parser: XMLParser, _ error: Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }
}
