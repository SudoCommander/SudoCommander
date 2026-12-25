import Darwin
import Foundation

/// There is deliberately no reader that accepts a model-supplied path. The file
/// descriptor and the directory entry must both match the approved inventory.
enum CopilotDocumentReader {
    private static let extensions: Set<String> = ["txt", "md", "markdown", "csv", "pdf", "docx", "xlsx", "pptx"]
    private static let maxBytes = 32 * 1_024 * 1_024

    static func supports(_ entry: CopilotInventoryEntry) -> Bool {
        !entry.isDirectory && extensions.contains(entry.url.pathExtension.lowercased())
    }

    static func read(_ entry: CopilotInventoryEntry, ocr: Bool) async throws -> CopilotReadResult {
        try Task.checkCancellation()
        guard supports(entry) else { throw CopilotReaderError.unsupported }
        guard entry.size >= 0, entry.size <= maxBytes else { throw CopilotReaderError.size }
        let task = Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                let data = try snapshot(entry)
                let output = CopilotReadBuffer()
                let ext = entry.url.pathExtension.lowercased()
                switch ext {
                case "pdf": try CopilotPDFReader.read(data, ocr: ocr, into: output)
                case "docx", "xlsx", "pptx": try CopilotOfficeReader.read(data, format: ext, into: output)
                default: try plainText(data, into: output)
                }
                try validate(entry)
                return output.result()
            }
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            task.cancel()
        }
    }

    private static func validate(_ entry: CopilotInventoryEntry) throws {
        try Task.checkCancellation()
        guard entry.relativePath.split(separator: "/").last.map(String.init) == entry.url.lastPathComponent,
              try CopilotInventoryScanner.validate(entry.url) == entry.stamp else { throw CopilotAnalysisError.stale }
    }

    private static func snapshot(_ entry: CopilotInventoryEntry) throws -> Data {
        try validate(entry)
        var path = entry.url.path
        if path.hasPrefix("/var/folders/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw CopilotAnalysisError.stale }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, try CopilotFileStamp(info) == entry.stamp else {
            throw CopilotAnalysisError.stale
        }
        var data = Data()
        let count = Int(entry.size)
        data.reserveCapacity(count)
        while data.count < count {
            try Task.checkCancellation()
            guard let part = try? handle.read(upToCount: min(262_144, count - data.count)), !part.isEmpty else {
                throw CopilotAnalysisError.stale
            }
            data.append(part)
        }
        guard fstat(descriptor, &info) == 0, try CopilotFileStamp(info) == entry.stamp else {
            throw CopilotAnalysisError.stale
        }
        try validate(entry)
        return data
    }

    private static func plainText(_ data: Data, into output: CopilotReadBuffer) throws {
        let utf16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let decoded = String(data: data, encoding: utf16 ? .utf16 : .utf8), !decoded.utf8.contains(0) else {
            throw CopilotReaderError.encoding
        }
        var text = ""
        var remaining = 100_000
        for scalar in decoded.unicodeScalars {
            if text.isEmpty && scalar.value == 0xFEFF { continue }
            remaining -= scalar.utf16.count
            if remaining < 0 {
                output.warn(String(localized: "Only the first 100,000 characters were read."))
                break
            }
            text.unicodeScalars.append(scalar)
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var chunk = ""
        var first = 0
        var last = 0
        func flush() {
            if chunk.isEmpty { return }
            let location = first == last ? String(localized: "Line \(first)") : String(localized: "Lines \(first)–\(last)")
            output.add(location, chunk)
            chunk = ""
        }
        for (index, line) in lines.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            try Task.checkCancellation()
            if output.full { output.truncated(); return }
            if index + 1 - first >= 18 || chunk.utf16.count + line.utf16.count > 2_000 { flush() }
            if chunk.isEmpty {
                if line.allSatisfy(\.isWhitespace) { continue }
                first = index + 1
            } else {
                chunk += "\n"
            }
            chunk += line
            last = index + 1
        }
        flush()
    }
}

enum CopilotReaderError: LocalizedError {
    case unsupported, size, encoding, protected, pdf, office, complexity

    var errorDescription: String? {
        switch self {
        case .unsupported: return String(localized: "Choose a PDF, DOCX, XLSX, PPTX, TXT, CSV or Markdown file.")
        case .size: return String(localized: "The document exceeds 32 MiB.")
        case .encoding: return String(localized: "The file contains binary data or an unknown encoding. Save it as UTF-8.")
        case .protected: return String(localized: "Protected documents cannot be read.")
        case .pdf: return String(localized: "The PDF could not be read.")
        case .office: return String(localized: "The Office document is damaged, protected or in an unsupported format.")
        case .complexity: return String(localized: "The document is too complex to read safely. Choose a smaller excerpt.")
        }
    }
}

/// One instance per document, confined to its reader task. Count UTF-16 units
/// like the request projection. Split on scalar boundaries, never half a pair.
final class CopilotReadBuffer {
    private var passages: [CopilotPassage] = []
    private var warnings: [String] = []
    private var skippedPagesWithoutOCR = false
    private var remaining = 90_000
    var full: Bool { remaining == 0 || passages.count >= 180 }

    func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    func truncated() {
        warn(String(localized: "The excerpt limit was reached. Some content was omitted."))
    }

    func omitted() {
        warn(String(localized: "Hidden content was omitted."))
    }

    func skipPageWithoutOCR() {
        skippedPagesWithoutOCR = true
        warn(String(localized: "Pages without text were skipped. Local OCR is off."))
    }

    func result() -> CopilotReadResult {
        if passages.isEmpty && warnings.isEmpty { warn(String(localized: "No readable text was found.")) }
        return CopilotReadResult(passages: passages, warnings: warnings, skippedPagesWithoutOCR: skippedPagesWithoutOCR)
    }

    static func label(_ value: String) -> String {
        var label = ""
        for scalar in value.unicodeScalars.prefix(100) {
            if scalar.properties.isWhitespace || unsafe(scalar) {
                if !label.isEmpty && !label.hasSuffix(" ") { label += " " }
            } else {
                label.unicodeScalars.append(scalar)
            }
        }
        return label.trimmingCharacters(in: .whitespaces)
    }

    private static func unsafe(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .format || scalar.properties.generalCategory == .control
            || scalar.value == 0xFFFE || scalar.value == 0xFFFF
    }

    /// Some PDF text layers contain only replacement characters or characters
    /// that add() turns into spaces. Such pages can benefit from local OCR.
    static func hasUsableText(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value != 0xFFFD && !unsafe($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    func add(_ location: String, _ text: String) {
        let split = text.utf16.count > 2_500
        var part = 0
        var chunk = ""
        var length = 0
        func flush() {
            let value = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                part += 1
                let reference = split ? String(localized: "\(location) · Part \(part)") : location
                passages.append(CopilotPassage(location: reference, text: value))
                remaining -= value.utf16.count
            }
            chunk = ""
            length = 0
        }
        for scalar in text.unicodeScalars {
            if length + scalar.utf16.count > min(remaining, 2_500) { flush() }
            guard !full, scalar.utf16.count <= remaining else {
                if scalar.utf16.count > remaining { remaining = 0 }
                truncated()
                return
            }
            if Self.unsafe(scalar) && scalar != "\t" && scalar != "\n" && scalar != "\r" {
                chunk += " "
                length += 1
            } else {
                chunk.unicodeScalars.append(scalar)
                length += scalar.utf16.count
            }
        }
        flush()
    }
}
