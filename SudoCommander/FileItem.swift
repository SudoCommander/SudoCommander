import Foundation
import AppKit
import UniformTypeIdentifiers

/// One entry of a panel listing: a local file or folder, a remote (SFTP) entry,
/// an archive entry or the synthetic ".." parent entry.
struct FileItem: Identifiable, Hashable {
    /// The kind of filesystem object; `.parent` marks the synthetic ".." entry.
    enum Kind: String {
        case parent
        case directory
        case regularFile
        case symbolicLink
        case alias
        case package
        case other
    }

    /// Identity across reloads; cursor, selection, compare marks and folder sizes use it as key.
    ///
    /// Local items use their path, remote and archive items their absolute URL string.
    /// The local and archive ".." entries use "__parent__", the remote one its URL.
    let id: String
    let url: URL
    let name: String
    /// The name as Finder shows it: localized, possibly without the extension.
    ///
    /// Remote and archive entries use `name`. Sorting and type-ahead use this name.
    let displayName: String
    let kind: Kind
    let size: Int64?
    let modificationDate: Date?
    let typeDescription: String
    let isHidden: Bool
    /// Whether the panel enters the item like a folder: folders and "..", but not packages.
    ///
    /// A local symbolic link to a folder is not directory-like; `PanelViewModel.enter()`
    /// resolves it. The remote listing marks links to folders as directory-like.
    let isDirectoryLike: Bool
    /// Bytes the file occupies on its volume (`totalFileAllocatedSize`), as opposed to the logical `size`.
    ///
    /// On exFAT with 128-KB clusters a 2-KB file occupies 128 KB, so logical sizes say
    /// little about what deleting would free. `nil` for remote and archive entries and
    /// when the value is unavailable.
    var allocatedSize: Int64? = nil
    /// Inode captured with the local listing. A path-based selection can outlive
    /// the item it originally pointed to while a watcher refresh is pending.
    var listedInode: UInt64?
    /// Presentation hint only. F8 checks the actual volumes again before asking for confirmation.
    var volumeMayLackTrash = false
    var isRecursiveSearchResult = false
    /// `true` when only the calendar day of `modificationDate` is known.
    ///
    /// This applies to archive entries older than half a year: `tar -tv` prints
    /// "Mar  5  2019" without a time of day. The Date Modified column then shows the
    /// date alone.
    var modificationDateIsDayOnly = false

    var isParentEntry: Bool { kind == .parent }

    /// Whether the entry is a directory on disk: folders, ".." and macOS packages (`.app`, `.xcodeproj`, …).
    ///
    /// Packages are presented like files (`isDirectoryLike == false`), so Enter opens them
    /// instead of navigating inside. Destination planning and containment checks still treat
    /// them as directories so copying onto an existing package hits the conflict dialog
    /// instead of silently nesting one bundle inside the other.
    var isDirectoryOnDisk: Bool { isDirectoryLike || kind == .package }

    /// Whether the size must be computed by walking the contents: folders and packages.
    ///
    /// A package (.app, photo library, .xcodeproj) is shown like a file but holds its
    /// bytes inside.
    var needsComputedSize: Bool { isDirectoryOnDisk }

    /// Returns the Finder "Kind" string for an extension, for entries without local resource values.
    ///
    /// Remote and archive entries use it, and so do local files without a system value.
    /// The source is the same as for local files: LaunchServices' kind string, read from an
    /// empty stand-in with that extension (``KindStringProbe``). So "budget.csv" is a
    /// "CSV Document" inside an archive as well. Extensionless files get the generic Finder
    /// fallback "Document". When the full name is known, use
    /// ``standardTypeDescription(forName:isDirectoryLike:isExecutable:fullNameLookup:)``.
    ///
    /// - Parameters:
    ///   - ext: The file extension without a dot; may be empty.
    ///   - isDirectoryLike: Whether the entry is a folder; then the result is "Folder"
    ///     (or the bundle kind for extensions such as "app").
    static func standardTypeDescription(forExtension ext: String, isDirectoryLike: Bool) -> String {
        if ext.isEmpty, !isDirectoryLike { return String(localized: "Document") }
        return standardTypeDescription(forName: ext.isEmpty ? "folder" : "item." + ext, isDirectoryLike: isDirectoryLike)
    }

    /// Returns the Finder "Kind" string for a file name that has no local file behind it.
    ///
    /// LaunchServices classifies by name and flags alone, so the result is identical to
    /// what `DirectoryLister` shows for a local file of that name: "Markdown document" for
    /// "notes.md", "Plain Text Document" for "README", "Unix Executable File" for an
    /// executable without extension, "Application" for a folder named "Tool.app".
    /// When the stand-in cannot be created, a folder gets "Folder", and a file the UTType
    /// description or "Document".
    ///
    /// - Parameters:
    ///   - name: The file name (last path component).
    ///   - isDirectoryLike: Whether the entry is a folder.
    ///   - isExecutable: Whether the entry has an execute bit; only matters for extensionless files.
    ///   - fullNameLookup: Whether an extensionless file may be classified by its full name
    ///     (README, Makefile, …), one probe per distinct name. Callers listing thousands of
    ///     extensionless names at once pass `false`; such files then get the generic kind
    ///     for their execute bit ("Document" or "Unix Executable File").
    static func standardTypeDescription(forName name: String, isDirectoryLike: Bool, isExecutable: Bool = false,
                                        fullNameLookup: Bool = true) -> String {
        if let kind = KindStringProbe.kindString(forName: name, isDirectory: isDirectoryLike,
                                                 isExecutable: isExecutable, fullNameLookup: fullNameLookup) {
            return kind
        }
        if isDirectoryLike { return String(localized: "Folder") }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty,
           let type = UTType(filenameExtension: ext),
           !type.isDynamic,
           let description = type.localizedDescription,
           !description.isEmpty {
            return description
        }
        return String(localized: "Document")
    }

    var isRemote: Bool { url.scheme == RemoteLocation.scheme }

    /// Virtual entry inside an opened archive (archive://…).
    var isArchiveEntry: Bool { url.scheme == ArchiveLocation.scheme }

    var systemIcon: NSImage {
        if isParentEntry { return Self.parentIcon }
        // Remote and archive entries do not exist locally, so `icon(forFile:)`
        // cannot be used. Folders get a symbol, files the icon of their extension.
        if isRemote || isArchiveEntry {
            if isDirectoryLike {
                return NSImage(systemSymbolName: "folder.fill", accessibilityDescription: String(localized: "Folder")) ?? NSImage()
            }
            let ext = (name as NSString).pathExtension
            if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
                return NSWorkspace.shared.icon(for: type)
            }
            return NSWorkspace.shared.icon(for: .data)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// Icon of the ".." entry: an accent-colored up arrow in a circle.
    ///
    /// It reads as an icon both small (table, 16–20 pt) and large (tile grid, 48 pt).
    /// `isTemplate = false` keeps the color in SwiftUI `Image(nsImage:)` and in
    /// `NSImageView`; a template would be tinted gray.
    ///
    /// A computed property, not a `static let`, so a change of the system accent color
    /// shows at the next render. The ".." row is drawn once per panel render, so the
    /// cost is negligible.
    private static var parentIcon: NSImage {
        // `arrowshape.up.circle.fill` is a solid, triangular arrow, bolder than the
        // thin `arrow.up.circle.fill`, which is the fallback when the system lacks it.
        let base = NSImage(systemSymbolName: "arrowshape.up.circle.fill",
                           accessibilityDescription: String(localized: "Parent Folder"))
            ?? NSImage(systemSymbolName: "arrow.up.circle.fill",
                       accessibilityDescription: String(localized: "Parent Folder"))
            ?? NSImage()
        // Bold weight makes the arrow visibly thicker where the symbol draws its
        // arrow as a stroke.
        let config = NSImage.SymbolConfiguration(hierarchicalColor: .controlAccentColor)
            .applying(NSImage.SymbolConfiguration(pointSize: 48, weight: .bold))
        let colored = base.withSymbolConfiguration(config) ?? base
        colored.isTemplate = false
        return colored
    }

    var sizeDescription: String {
        guard let size, !isDirectoryLike else { return "—" }
        return ByteCountFormatter.fileSize(size)
    }

    /// Builds the size-cell tooltip: "Logical size · On disk" for files, "Contents ·
    /// On disk" for folders with a computed size.
    ///
    /// - Parameter folderState: The computed-size state of a folder or package; ignored for plain files.
    /// - Returns: The tooltip text, or `nil` where the on-disk value is unknown
    ///   (remote/archive entries, size still computing).
    func sizeTooltip(folderState: FolderSizeState?) -> String? {
        let fmt = { ByteCountFormatter.fileSize($0) }
        if needsComputedSize {
            guard case .computed(let logical, let allocated)? = folderState else { return nil }
            return String(localized: "Contents: \(fmt(logical)) · On disk: \(fmt(allocated))")
        }
        guard let size, let allocated = allocatedSize else { return nil }
        return String(localized: "Logical size: \(fmt(size)) · On disk: \(fmt(allocated))")
    }

    var modificationDescription: String {
        guard let modificationDate else { return "" }
        let formatter = modificationDateIsDayOnly ? Self.dayFormatter : Self.dateFormatter
        return formatter.string(from: modificationDate)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    /// Date without a time of day, for `modificationDateIsDayOnly` entries.
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()
}

/// Category grouping of the tile view ("Use groups").
///
/// Groups roughly as Finder does (folders, images, PDF documents, …). `order` fixes the
/// order of the groups; `label` is the localized heading. The grouping is extension-based
/// with a UTType fallback: office files (docx, xlsx) are technically ZIP archives, and
/// UTType conformance alone would file them under "Archives".
enum GridGrouping {
    /// Assigns an item to its tile-view category.
    ///
    /// - Returns: The sort `order` of the group (folders 0, unknown 99) and its localized `label`.
    static func group(for item: FileItem) -> (order: Int, label: String) {
        if item.isDirectoryLike { return (0, String(localized: "Folders")) }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf":
            return (1, String(localized: "PDF Documents"))
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp", "svg", "icns":
            return (2, String(localized: "Images"))
        case "mp4", "mov", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "wmv":
            return (3, String(localized: "Movies"))
        case "mp3", "wav", "aac", "flac", "m4a", "aiff", "aif", "ogg":
            return (4, String(localized: "Audio"))
        case "xls", "xlsx", "ods", "csv", "tsv", "numbers":
            return (5, String(localized: "Spreadsheets"))
        case "ppt", "pptx", "odp", "key":
            return (6, String(localized: "Presentations"))
        case "doc", "docx", "odt", "rtf", "rtfd", "pages", "tex", "txt", "md", "markdown":
            return (7, String(localized: "Documents"))
        case "zip", "tar", "gz", "tgz", "bz2", "7z", "rar", "xz", "jar":
            return (8, String(localized: "Archives"))
        case "app", "dmg", "pkg":
            return (9, String(localized: "Applications"))
        default:
            if let type = UTType(filenameExtension: ext) {
                if type.conforms(to: .image) { return (2, String(localized: "Images")) }
                if type.conforms(to: .movie) || type.conforms(to: .audiovisualContent) { return (3, String(localized: "Movies")) }
                if type.conforms(to: .audio) { return (4, String(localized: "Audio")) }
                if type.conforms(to: .sourceCode) || type.conforms(to: .text) { return (7, String(localized: "Documents")) }
                if type.conforms(to: .archive) { return (8, String(localized: "Archives")) }
            }
            return (99, String(localized: "Other"))
        }
    }
}

/// Finder "Kind" strings for items that exist only inside an archive or on a remote host.
///
/// `URLResourceValues.localizedTypeDescription` — the source of the Kind column for local
/// files — is the only public API that returns LaunchServices' kind string ("Markdown
/// document", "CSV Document", "Plain Text Document"). `UTType.localizedDescription`
/// returns the type declaration's own wording instead ("Markdown text file",
/// "comma-separated values", "text") and knows nothing about well-known names such as
/// README or Makefile, executables without extension, or bundle folders (.app).
/// LaunchServices derives the kind from the name and the item's flags alone, never from
/// its content, so an empty stand-in with the same name yields the identical string.
/// The stand-in is created in a private temporary folder, read and removed again;
/// results are cached per extension (per full name for extensionless files).
enum KindStringProbe {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    /// Bound against archives with thousands of distinct extensionless names (a Git
    /// object store, say); the per-name entries are dropped first when it is reached.
    private static let cacheLimit = 4096

    /// Returns the kind string, or `nil` when the stand-in cannot be created or read.
    ///
    /// Thread-safe; the first call per key costs a few file-system calls (about 0.2 ms).
    ///
    /// - Parameters:
    ///   - name: The file name (last path component, no "/").
    ///   - isDirectory: Whether to probe with a folder instead of a file.
    ///   - isExecutable: Whether the stand-in file gets execute bits; only matters for extensionless names.
    ///   - fullNameLookup: Whether an extensionless name is probed as itself (README, Makefile, …)
    ///     or as a generic stand-in that only carries the execute bit.
    static func kindString(forName name: String, isDirectory: Bool, isExecutable: Bool, fullNameLookup: Bool = true) -> String? {
        let ext = (name as NSString).pathExtension
        let probeName: String
        let key: String
        if isDirectory {
            probeName = ext.isEmpty ? "folder" : "folder." + ext
            key = "d:" + ext.lowercased()
        } else if !ext.isEmpty {
            // Names with an extension are classified by the extension alone.
            probeName = "item." + ext
            key = "f:" + ext.lowercased()
        } else if fullNameLookup {
            // Extensionless names: LaunchServices knows README, Makefile, … and
            // reports executables as "Unix Executable File".
            probeName = name
            key = (isExecutable ? "x:" : "n:") + name
        } else {
            // Generic stand-in: the answer for every extensionless name without a special rule.
            probeName = "item"
            key = isExecutable ? "x:" : "n:"
        }
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        guard let kind = probe(name: probeName, isDirectory: isDirectory, isExecutable: isExecutable) else { return nil }
        if cache.count >= cacheLimit {
            // Drop the per-name entries first; the extension entries are few and shared by most rows.
            cache = cache.filter { !$0.key.hasPrefix("n:") && !$0.key.hasPrefix("x:") }
            if cache.count >= cacheLimit { cache.removeAll() }
        }
        cache[key] = kind
        return kind
    }

    private static func probe(name: String, isDirectory: Bool, isExecutable: Bool) -> String? {
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory
            .appendingPathComponent("SudoCommander-kind-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        defer { try? fileManager.removeItem(at: folder) }
        let standIn = folder.appendingPathComponent(name, isDirectory: isDirectory)
        if isDirectory {
            guard (try? fileManager.createDirectory(at: standIn, withIntermediateDirectories: false)) != nil else { return nil }
        } else {
            let attributes: [FileAttributeKey: Any]? = isExecutable ? [.posixPermissions: 0o755] : nil
            guard fileManager.createFile(atPath: standIn.path, contents: nil, attributes: attributes) else { return nil }
        }
        guard let kind = try? standIn.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription,
              !kind.isEmpty else { return nil }
        return kind
    }
}

extension ByteCountFormatter {
    /// Formats a size in the file count style, with "0 bytes" for an empty file.
    ///
    /// The formatter's default "Zero KB" stood out next to "10 bytes".
    static func fileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }
}
