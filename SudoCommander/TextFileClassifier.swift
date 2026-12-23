import Foundation
import UniformTypeIdentifiers
import Darwin

/// Classifies files for the built-in viewers: text-like, PDF or Office document.
///
/// `isTextLike(_:)` decides whether a file opens in the built-in source viewer/editor
/// (text, source code, scripts, configs). The decision is layered, cheapest first:
///
/// A recognized PDF or Office document is never a source-editing candidate.
/// For the remaining regular files:
/// 1. Known text extension → yes
/// 2. Known text file name (Makefile, Dockerfile, .bashrc, …) → yes
/// 3. macOS `UTType` conforms to plain text / source code / script → yes
/// 4. Content sniff (first 4 KB): empty file, shebang, UTF-8/UTF-16 BOM, or valid UTF-8 without NUL bytes → yes
/// 5. Otherwise → no, treat as binary
enum TextFileClassifier {
    enum Kind { case pdf, richDocument, text, other }

    /// File extensions that are almost certainly text. Lowercase, no dot.
    private static let textExtensions: Set<String> = [
        // Plain documents
        "txt", "text", "md", "markdown", "mdown", "mkd", "rst", "adoc", "asciidoc", "org",
        "rtf",   // technically rich text, but viewable as text
        "log", "csv", "tsv", "tab",

        // Web
        "html", "htm", "xhtml", "xml", "svg", "xsl", "xslt", "rss", "atom",
        "css", "scss", "sass", "less", "styl",

        // Scripting / shells
        "sh", "bash", "zsh", "fish", "ksh", "command", "tool",
        "ps1", "psm1", "psd1", "bat", "cmd",
        "py", "pyw", "pyx", "rb", "erb", "pl", "pm", "t",
        "php", "phtml", "lua", "tcl", "awk", "sed", "expect",
        "vim", "vimrc",
        "r", "rmd",

        // JS / TS
        "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte",
        "json", "json5", "jsonc", "geojson", "ndjson",

        // Native / systems
        "c", "h", "cc", "cpp", "cxx", "hpp", "hxx", "hh",
        "m", "mm", "swift", "swiftinterface",
        "go", "rs", "zig", "d", "nim", "v",
        "kt", "kts", "java", "scala", "sc", "groovy", "gradle",
        "cs", "vb", "fs", "fsx", "fsi", "fsproj", "csproj", "vbproj",
        "asm", "s",

        // Functional / academic
        "hs", "lhs", "ml", "mli", "ex", "exs", "erl", "hrl", "clj", "cljs", "cljc",
        "lisp", "el", "scm", "rkt",

        // Data / config
        "yaml", "yml", "toml", "ini", "conf", "cfg", "properties", "env", "envrc",
        "service", "socket", "timer", "target", "mount",
        "rules", "policy",
        "editorconfig", "gitignore", "gitattributes", "gitconfig", "gitmodules",
        "npmrc", "nvmrc", "yarnrc", "babelrc", "eslintrc", "prettierrc",
        "dockerfile", "dockerignore",
        "tf", "tfvars", "hcl",

        // Build / packaging
        "make", "mk", "mak", "cmake",
        "ninja", "bzl", "bazel", "build", "workspace",

        // Documents (source)
        "tex", "ltx", "latex", "sty", "cls", "bib",
        "diff", "patch",

        // Database
        "sql", "psql", "mysql",

        // Schema / IDL
        "graphql", "gql", "proto", "thrift", "avsc",

        // Misc
        "ass", "srt", "vtt",   // subtitles
        "ics", "vcf",          // calendar / contact
        "po", "pot",           // gettext translations
        "asp", "aspx", "jsp", "ejs", "pug", "haml", "slim",
        "ftl", "vm", "twig", "liquid", "mustache", "handlebars", "hbs",
        "scratch"
    ]

    /// File names that are reliably text even without an extension.
    ///
    /// They are matched case-insensitively against the full file name.
    private static let textFilenames: Set<String> = [
        "makefile", "gnumakefile", "bsdmakefile",
        "dockerfile", "containerfile",
        "rakefile", "gemfile", "podfile", "fastfile", "appfile", "matchfile",
        "vagrantfile", "berksfile", "guardfile", "thorfile", "buildfile",
        "readme", "license", "licence", "changelog", "authors", "contributors",
        "notice", "todo", "copying", "install", "news", "history", "version",
        "manifest", "credits", "thanks",
        ".bash_profile", ".bashrc", ".zshrc", ".zprofile", ".profile",
        ".inputrc", ".vimrc", ".gvimrc", ".tmux.conf", ".screenrc",
        ".gitignore", ".gitattributes", ".gitconfig", ".gitmodules",
        ".editorconfig", ".npmrc", ".nvmrc", ".yarnrc", ".eslintrc", ".prettierrc",
        ".env", ".envrc"
    ]

    /// Maximum bytes read for the content sniff.
    private static let sniffByteCount = 4096

    /// Predicates used outside the opening path cannot identify an unreadable file.
    static func kind(of url: URL) -> Kind {
        (try? kindForOpening(of: url)) ?? .other
    }

    /// F3 and F4 must report a denied read before handing the file to another viewer.
    static func kindForOpening(of url: URL) throws -> Kind {
        do {
            return try inspect(url)
        } catch {
            let failure = error as NSError
            let denied = failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code)
            guard denied || (error as? CocoaError)?.code == .fileReadNoPermission else { return .other }
            throw FileOperationError(message: String(localized:
                "“\(url.lastPathComponent)” could not be read: \(POSIXFileSystem.reason(for: EACCES))"))
        }
    }

    private static func inspect(_ url: URL) throws -> Kind {
        let url = url.resolvingSymlinksInPath()
        let facts = try url.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey, .contentTypeKey, .isReadableKey])
        guard facts.isRegularFile == true, facts.isAliasFile != true else { return .other }
        // Even types identified without reading a prefix (PDF, Office) need read access.
        if facts.isReadable == false { throw CocoaError(.fileReadNoPermission) }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" || facts.contentType?.conforms(to: .pdf) == true { return .pdf }
        if ["docx", "doc", "odt"].contains(ext) { return .richDocument }
        // Plists can be binary. A name alone cannot make a PDF or an Office container editable.
        let namedText = ext != "plist" && (isTextByExtensionOrFilename(url) || isTextByUTType(facts.contentType))
        guard let bytes = try prefix(of: url, count: namedText ? 12 : sniffByteCount) else { return .other }
        if hasPDFHeader(bytes) { return .pdf }
        if hasBinaryContainerHeader(bytes) { return .other }
        return namedText || isTextByContentSniff(bytes) ? .text : .other
    }

    static func isTextLike(_ url: URL) -> Bool { kind(of: url) == .text }
    static func isRichDocument(_ url: URL) -> Bool { kind(of: url) == .richDocument }
    static func isPDF(_ url: URL) -> Bool { kind(of: url) == .pdf }

    // MARK: - Layered checks

    private static func isTextByExtensionOrFilename(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty, textExtensions.contains(ext) { return true }
        let name = url.lastPathComponent.lowercased()
        return textFilenames.contains(name)
    }

    private static func isTextByUTType(_ type: UTType?) -> Bool {
        guard let utType = type else { return false }
        // Conformance set covers: plain text, source code, all script types
        // (shell, php, perl, python, ruby, applescript, …), XML, JSON.
        let textTypes: [UTType] = [.plainText, .sourceCode, .shellScript, .script, .xml, .json]
        return textTypes.contains { utType.conforms(to: $0) }
    }

    /// Read at most one prefix and check the actual descriptor before reading.
    private static func prefix(of url: URL, count: Int) throws -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try handle.read(upToCount: count) ?? Data()
    }

    /// The actual first line, not a substring inside a source file that discusses PDFs.
    private static func hasPDFHeader(_ bytes: Data) -> Bool {
        let header = Array(bytes.prefix(9))
        return header.count == 9 && header.starts(with: "%PDF-".utf8)
            && (48...57).contains(header[5]) && header[6] == 46 && (48...57).contains(header[7])
            && (header[8] == 10 || header[8] == 13)
    }

    /// ZIP (including empty or split archives) and legacy compound files can be Office
    /// documents, but the signature alone does not identify a particular document format.
    private static func hasBinaryContainerHeader(_ bytes: Data) -> Bool {
        // A downloaded Finder bookmark can lack its original metadata.
        bytes.starts(with: "book\0\0\0\0mark".utf8)
            || bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) || bytes.starts(with: [0x50, 0x4B, 0x05, 0x06])
            || bytes.starts(with: [0x50, 0x4B, 0x07, 0x08])
            || bytes.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    }

    /// Returns whether the first 4 KB of the file look like text.
    ///
    /// The checks run in this order:
    /// - Empty file → text (harmless to show)
    /// - Shebang (`#!`) → text (script without extension)
    /// - UTF-8 or UTF-16 BOM → text; this also covers UTF-32LE, but not UTF-32BE
    /// - NUL byte (0x00) → binary
    /// - Strict UTF-8 decoding succeeds → text, otherwise binary
    private static func isTextByContentSniff(_ data: Data) -> Bool {
        if data.isEmpty { return true }   // empty file: harmless to show
        if data.starts(with: [0x23, 0x21]) { return true }   // shebang `#!`
        // Common BOMs
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return true }   // UTF-8 BOM
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return true }
        // Binary marker: NUL byte
        if data.contains(0x00) { return false }
        // If we hit the fixed 4 KB sniff boundary, a multi-byte UTF-8 character
        // may be cut in half; trim only that trailing partial sequence.
        let slice = data.count == sniffByteCount ? Self.trimmingIncompleteTrailingUTF8(data) : data
        // Strict UTF-8 decode of the sniffed slice
        return String(data: slice, encoding: .utf8) != nil
    }

    /// Strips an incomplete trailing multi-byte UTF-8 sequence left when a file was
    /// cut at a fixed byte boundary (such as the 4 KB sniff or an 8 MB preview).
    static func trimmingIncompleteTrailingUTF8(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var continuations = 0
        while end > 0 && continuations < 3 && (data[data.startIndex + end - 1] & 0xC0) == 0x80 {
            end -= 1
            continuations += 1
        }
        guard end > 0 else { return data }
        let lead = data[data.startIndex + end - 1]
        let expectedLength: Int
        if lead < 0x80 { expectedLength = 1 }
        else if (lead & 0xE0) == 0xC0 { expectedLength = 2 }
        else if (lead & 0xF0) == 0xE0 { expectedLength = 3 }
        else if (lead & 0xF8) == 0xF0 { expectedLength = 4 }
        else { return data }
        return (continuations + 1) < expectedLength ? data.prefix(end - 1) : data
    }
}
