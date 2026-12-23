import Foundation
import UniformTypeIdentifiers

/// Templates for "New ▸" in the context menu and for File ▸ New File.
///
/// The enum knows menu title, symbol, extension and default name, and it
/// produces the file bytes. `AppViewModel` asks for the name and creates the
/// file.
enum FileTemplate: CaseIterable, Equatable {
    case text
    case word
    case googleDoc
    case webLink

    var menuTitle: String {
        switch self {
        case .text: return String(localized: "Text File (.txt)")
        case .word: return String(localized: "Word Document (.docx)")
        case .googleDoc: return String(localized: "Google Document (.gdoc)")
        case .webLink: return String(localized: "Web Link (.webloc)")
        }
    }

    var symbolName: String {
        switch self {
        case .text: return "doc.text"
        case .word: return "doc.richtext"
        case .googleDoc: return "globe"
        case .webLink: return "link"
        }
    }

    var fileExtension: String {
        switch self {
        case .text: return "txt"
        case .word: return "docx"
        case .googleDoc: return "gdoc"
        case .webLink: return "webloc"
        }
    }

    var defaultBaseName: String {
        switch self {
        case .text: return String(localized: "New Text File")
        case .word: return String(localized: "New Word Document")
        case .googleDoc: return String(localized: "New Google Document")
        case .webLink: return String(localized: "New Web Link")
        }
    }

    /// Only the web link needs a URL from the user.
    var needsURL: Bool { self == .webLink }

    /// Produces the initial file bytes for this template.
    ///
    /// - Parameter url: The web address for `.webLink`; ignored by all other templates.
    ///   A missing URL yields a `.webloc` with an empty address.
    /// - Returns: The file content; empty for `.text`.
    /// - Throws: Currently never throws; every case returns its data directly.
    func makeContents(url: String? = nil) throws -> Data {
        switch self {
        case .text:
            return Data()
        case .googleDoc:
            // Google Drive .gdoc format: JSON with `url`. "docs.new" creates
            // a new document on open (with Google Drive installed).
            // Without Google Drive the file is readable JSON.
            return Data(#"{"url": "https://docs.new"}"#.utf8)
        case .webLink:
            return Self.weblocData(urlString: url ?? "")
        case .word:
            return Self.minimalDocxData()
        }
    }

    // MARK: - Name/URL helpers (static, unit-testable)

    /// The file name for a name the user typed.
    ///
    /// A text file keeps a typed extension of a text format or an unknown one
    /// ("Notes.md", "app.conf"), instead of becoming "Notes.md.txt". Every other
    /// template, and a name without a usable extension ("v1.2", "song.mp3"),
    /// gets the template's extension.
    func fileName(for typed: String) -> String {
        guard self == .text else { return Self.ensureExtension(typed, ext: fileExtension) }
        let ext = (typed as NSString).pathExtension
        let isWord = !ext.isEmpty && ext.count <= 12 && ext.contains(where: \.isLetter)
            && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        guard isWord, let type = UTType(filenameExtension: ext), type.isDynamic || type.conforms(to: .text) else {
            return Self.ensureExtension(typed, ext: fileExtension)
        }
        return typed
    }

    /// Appends the extension if it isn't already there (case-insensitively).
    static func ensureExtension(_ baseName: String, ext: String) -> String {
        let lower = baseName.lowercased()
        if lower.hasSuffix(".\(ext.lowercased())") { return baseName }
        return "\(baseName).\(ext)"
    }

    /// Normalizes a web address: prepends "https://" if no
    /// scheme is present, and requires a host.
    ///
    /// - Returns: The normalized http(s) address, or `nil` if the input is empty,
    ///   has no host or uses a scheme other than http/https.
    static func normalizedWebURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "https://", trimmed.lowercased() != "http://" else {
            return nil
        }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: withScheme),
              let host = components.host, !host.isEmpty,
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return withScheme
    }

    /// Derives a file base name from the URL (host without "www.").
    ///
    /// - Returns: The host name, or the localized "Web Link" if the URL has no host.
    static func webLinkBaseName(from urlString: String) -> String {
        guard let host = URLComponents(string: urlString)?.host else { return String(localized: "Web Link") }
        let trimmed = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return trimmed.isEmpty ? String(localized: "Web Link") : trimmed
    }

    // MARK: - .webloc (macOS-native web shortcut)

    /// Encodes a `.webloc` file: an XML property list with a single `URL` key.
    ///
    /// - Returns: The plist bytes, or empty data if serialization fails.
    static func weblocData(urlString: String) -> Data {
        let plist: [String: Any] = ["URL": urlString]
        return (try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0
        )) ?? Data()
    }

    // MARK: - .docx (minimal valid OOXML container)

    /// Builds an empty but Word/Pages-openable .docx.
    ///
    /// The result is a ZIP with the three mandatory parts `[Content_Types].xml`, `_rels/.rels` and
    /// `word/document.xml`. STORED (uncompressed) is valid per the OPC spec.
    static func minimalDocxData() -> Data {
        // Built from short concatenated lines instead of a multiline literal, so
        // no line exceeds the lint limit and no \\ continuation is needed.
        let xmlDecl = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let ns = "http://schemas.openxmlformats.org"
        let contentTypes = xmlDecl
            + "<Types xmlns=\"\(ns)/package/2006/content-types\">"
            + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
            + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
            + "<Override PartName=\"/word/document.xml\" ContentType=\"application/vnd."
            + "openxmlformats-officedocument.wordprocessingml.document.main+xml\"/>"
            + "</Types>"
        let rels = xmlDecl
            + "<Relationships xmlns=\"\(ns)/package/2006/relationships\">"
            + "<Relationship Id=\"rId1\" Type=\"\(ns)/officeDocument/2006/relationships/officeDocument\" "
            + "Target=\"word/document.xml\"/>"
            + "</Relationships>"
        let document = xmlDecl
            + "<w:document xmlns:w=\"\(ns)/wordprocessingml/2006/main\">"
            + "<w:body><w:p/></w:body></w:document>"
        var zip = ZipWriter()
        // [Content_Types].xml deliberately as the first entry (OPC convention).
        zip.addStored(path: "[Content_Types].xml", data: Data(contentTypes.utf8))
        zip.addStored(path: "_rels/.rels", data: Data(rels.utf8))
        zip.addStored(path: "word/document.xml", data: Data(document.utf8))
        return zip.finish()
    }
}

/// Minimal ZIP writer: STORED entries only, no compression.
///
/// Enough for a valid OOXML (.docx) container without an external `zip`
/// process, and therefore unit-testable (`unzip -t` verifies the structure).
struct ZipWriter {
    private struct Entry {
        let path: String
        let size: UInt32
        let crc: UInt32
        let offset: UInt32
    }
    private var output = Data()
    private var entries: [Entry] = []

    /// Appends an uncompressed (STORED) entry with its local file header.
    ///
    /// - Parameters:
    ///   - path: The entry path inside the archive, with `/` separators.
    ///   - data: The entry content.
    mutating func addStored(path: String, data: Data) {
        let offset = UInt32(output.count)
        let crc = Self.crc32(data)
        let nameBytes = Array(path.utf8)
        let size = UInt32(data.count)

        output.append(Self.le32(0x0403_4b50))         // Local file header signature
        output.append(Self.le16(20))                  // Version needed
        output.append(Self.le16(0))                   // Flags
        output.append(Self.le16(0))                   // Method: 0 = stored
        output.append(Self.le16(0))                   // Mod-time
        output.append(Self.le16(0))                   // Mod-Date
        output.append(Self.le32(crc))
        output.append(Self.le32(size))                // Compressed size
        output.append(Self.le32(size))                // Uncompressed size
        output.append(Self.le16(UInt16(nameBytes.count)))
        output.append(Self.le16(0))                   // Extra length
        output.append(contentsOf: nameBytes)
        output.append(data)

        entries.append(Entry(path: path, size: size, crc: crc, offset: offset))
    }

    /// Appends the central directory and the end record and returns the complete archive.
    ///
    /// Call once, after the last `addStored(path:data:)`.
    mutating func finish() -> Data {
        let cdStart = UInt32(output.count)
        var central = Data()
        for entry in entries {
            let nameBytes = Array(entry.path.utf8)
            central.append(Self.le32(0x0201_4b50))    // central-directory signature
            central.append(Self.le16(20))             // Version made by
            central.append(Self.le16(20))             // Version needed
            central.append(Self.le16(0))              // Flags
            central.append(Self.le16(0))              // Method: stored
            central.append(Self.le16(0))              // Mod-time
            central.append(Self.le16(0))              // Mod-Date
            central.append(Self.le32(entry.crc))
            central.append(Self.le32(entry.size))
            central.append(Self.le32(entry.size))
            central.append(Self.le16(UInt16(nameBytes.count)))
            central.append(Self.le16(0))              // Extra
            central.append(Self.le16(0))              // Comment
            central.append(Self.le16(0))              // Disk number
            central.append(Self.le16(0))              // internal attributes
            central.append(Self.le32(0))              // External attributes
            central.append(Self.le32(entry.offset))
            central.append(contentsOf: nameBytes)
        }
        output.append(central)

        output.append(Self.le32(0x0605_4b50))         // End-of-Central-Directory
        output.append(Self.le16(0))                   // Disk number
        output.append(Self.le16(0))                   // Disk with CD
        output.append(Self.le16(UInt16(entries.count)))
        output.append(Self.le16(UInt16(entries.count)))
        output.append(Self.le32(UInt32(central.count)))
        output.append(Self.le32(cdStart))
        output.append(Self.le16(0))                   // Comment length
        return output
    }

    // MARK: Little-Endian + CRC32

    private static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff)])
    }

    private static func le32(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 24) & 0xff)
        ])
    }

    /// Computes the standard CRC-32 (polynomial 0xEDB88320), as required by ZIP.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return crc ^ 0xffff_ffff
    }
}
