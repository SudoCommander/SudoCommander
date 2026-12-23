import Darwin
import Foundation

/// Local metadata only. File contents, bookmarks, thumbnails and document APIs
/// are outside this scanner. The model sees only the separately approved projection.
enum CopilotInventoryScanner {
    private static let maxEntries = 250
    private static let maxInspected = 4_096
    private static let maxDepth = 128

    private static let sensitiveParts: Set<String> = [
        "env", "key", "pem", "pfx", "p12", "p8", "ppk", "kdb", "kdbx", "jks", "keystore", "gpg", "pgp", "asc",
        "ovpn", "snk", "der", "rdp", "p7b", "p7c", "p7m", "p7s", "cer", "crt", "csr", "authorized_keys", "known_hosts",
        "auth", "passwd", "shadow", "netrc", "npmrc", "htpasswd", "htaccess", "kubeconfig", "keychain", "keychain-db",
        "keychains", "mobileprovision", "provisionprofile", "mobileconfig", "1password", "opvault", "agilekeychain",
        "enc", "encrypted", "aes", "age", "crypt", "vault", "lnk", "url", "website", "webloc", "inetloc", "icloud"
    ]
    private static let sensitiveFragments = [
        "credential", "secret", "password", "passwort", "passphrase", "privatekey", "apikey", "accesskey", "token",
        "zugangsdaten", "kennwort", "recoverykey", "wiederherstellungsschlüssel", "clientsecret", "authcode", "seedphrase"
    ]
    private static let sensitivePrefixes = [
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "id_xmss", "ssh_host_", "sk-", "ghp_", "github_pat_", "xoxb-", "akia"
    ]

    /// Check individual *components*, including directory names and names offered
    /// by a plan. Backups such as service.pem.bak must be excluded too.
    static func allowedName(_ name: String) -> Bool {
        guard CopilotParser.validFolderName(name), !name.hasPrefix("~$") else { return false }
        let lower = name.precomposedStringWithCompatibilityMapping.lowercased()
        let parts = lower.split(separator: ".")
        guard CopilotParser.validFolderName(lower), !lower.hasPrefix("~$"),
              !sensitivePrefixes.contains(where: lower.hasPrefix),
              !parts.contains(where: { sensitiveParts.contains(String($0)) }),
              !parts.dropFirst().contains("alias"),
              lower.range(of: #"~[0-9]"#, options: .regularExpression) == nil else { return false }
        let compact = lower.filter { $0.isLetter || $0.isNumber }
        return !sensitiveFragments.contains(where: compact.contains)
    }

    /// Check ancestry and the current metadata. Reused immediately before a plan
    /// accesses an existing item. Call on a worker, never on the main actor.
    static func validate(_ url: URL) throws -> CopilotFileStamp {
        try Task.checkCancellation()
        let path = try checkedPath(url)
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.count <= maxDepth else { throw InventoryError.root }
        var parent = open("/", O_SEARCH | O_CLOEXEC)
        guard parent >= 0 else { throw InventoryError.root }
        defer { close(parent) }
        var prefix = ""
        for (index, name) in components.enumerated() {
            try Task.checkCancellation()
            guard allowedName(name) else { throw InventoryError.root }
            prefix += "/" + name
            let last = index == components.count - 1
            let item = URL(fileURLWithPath: prefix, isDirectory: !last || url.hasDirectoryPath)
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw InventoryError.root }
            let stamp = try CopilotFileStamp(info)
            guard last || stamp.isDirectory else { throw InventoryError.root }
            if last || !infrastructure.contains(prefix) {
                try checkMetadata(item, info: info, expectedName: name, ancestor: !last)
            }
            if last {
                guard try CopilotFileStamp(url) == stamp else { throw CopilotAnalysisError.stale }
                return stamp
            }
            let next = openat(parent, name, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw InventoryError.root }
            close(parent)
            parent = next
            var opened = stat()
            guard fstat(parent, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                throw CopilotAnalysisError.stale
            }
        }
        throw InventoryError.root
    }

    // Some system ancestors of ordinary folders are hidden, including /private.
    // They are never themselves offered as inventory roots.
    private static let infrastructure: Set<String> = [
        "/Users", "/Volumes", "/private", "/private/tmp", "/private/var", "/private/var/folders"
    ]

    private static func checkedPath(_ url: URL) throws -> String {
        guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw InventoryError.root }
        var path = url.path
        // macOS's standard aliases are the only exceptions to no-follow traversal.
        // Never resolve arbitrary symlinks, including those in ancestors.
        if path.hasPrefix("/var/folders/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let lower = path.lowercased()
        guard !infrastructure.contains(path),
              !["/system/", "/library/", "/usr/", "/dev/", "/bin/", "/sbin/", "/network/", "/cores/"].contains(where: {
                  (lower + "/").hasPrefix($0)
              }) else { throw InventoryError.root }
        if lower.hasPrefix("/private/"), !path.hasPrefix("/private/var/folders/"), !path.hasPrefix("/private/tmp/") {
            throw InventoryError.root
        }
        return path
    }

    /// Reject dataless entries *before* asking Foundation about package or alias
    /// metadata. Volume encryption (FileVault) does not imply per-file protection.
    private static func checkMetadata(_ url: URL, info: stat, expectedName: String, ancestor: Bool = false) throws {
        // The system protects the temporary directory and its parents against
        // removal (SF_NOUNLINK). This does not protect their ordinary children.
        let excluded = UInt32(UF_HIDDEN | UF_DATAVAULT | SF_RESTRICTED | SF_IMMUTABLE | SF_DATALESS)
            | (ancestor ? 0 : UInt32(SF_NOUNLINK))
        guard info.st_flags & excluded == 0 else { throw InventoryError.root }
        let values = try url.resourceValues(forKeys: [
            .nameKey, .fileIdentifierKey, .volumeIsLocalKey, .isAliasFileKey, .isHiddenKey, .isPackageKey,
            .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .fileProtectionKey, .isVolumeKey
        ])
        guard values.volumeIsLocal == true, values.isHidden != true, values.isAliasFile != true, values.isPackage != true,
              values.isSymbolicLink != true, values.name == expectedName,
              values.fileIdentifier == info.st_ino || verifiedExFATRoot(url, info: info, values: values),
              values.ubiquitousItemDownloadingStatus != .notDownloaded else { throw InventoryError.root }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == nil { throw InventoryError.root }
        // Until-first-unlock is the standard class of ordinary files on this Mac.
        // Stronger protection and unknown future classes are excluded.
        if let protection = values.fileProtection, protection != URLFileProtection.none,
           protection != .completeUntilFirstUserAuthentication { throw InventoryError.root }
    }

    /// Foundation can report the synthetic identifier 2 for the volume root
    /// while exFAT reports its actual cluster through stat. Accept only the
    /// mount point itself, independently opened without following any links.
    private static func verifiedExFATRoot(_ url: URL, info: stat, values: URLResourceValues) -> Bool {
        guard values.isVolume == true, values.fileIdentifier == 2, info.st_mode & S_IFMT == S_IFDIR else { return false }
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var root = stat(), volume = statfs()
        guard fstat(descriptor, &root) == 0, root.st_dev == info.st_dev, root.st_ino == info.st_ino,
              fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        let exFAT = withUnsafeBytes(of: &volume.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("exfat".utf8) }
        guard exFAT else { return false }
        return withUnsafeBytes(of: &volume.f_mntonname) { $0.prefix { $0 != 0 }.elementsEqual(url.path.utf8) }
    }

    /// A partial list is explicit. No data leaves this function except the
    /// inventory, and cancellation never returns a partial result as complete.
    static func scan(_ request: CopilotInventoryRequest) async throws -> CopilotInventory {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { try collect(request) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            task.cancel()
        }
    }

    private static func collect(_ request: CopilotInventoryRequest) throws -> CopilotInventory {
        guard (request.scope == .both) == (request.destination != nil),
              (request.scope == .selection) == !request.selection.isEmpty else { throw InventoryError.scope }
        let source = try Walker(root: request.source, target: false, recursive: request.recursive, selection: request.selection)
        var sides = [source]
        if let destination = request.destination {
            let other = try Walker(root: destination, target: true, recursive: request.recursive, selection: [])
            guard source.rootStamp.identity != other.rootStamp.identity else { throw InventoryError.identical }
            sides.append(other)
        }

        // Reserve both JSON brackets, commas, and the maximum ID width even
        // before sorting and assigning the final, stable 1-based identifiers.
        var remaining = 23_998
        var entries: [CopilotInventoryEntry] = []
        while sides.contains(where: { !$0.done }) {
            for side in sides where !side.done {
                guard let entry = try side.next() else { continue }
                let length = max(48 + entry.relativePath.utf16.count, try entry.modelRow().utf16.count + 1)
                guard entries.count < maxEntries, length <= remaining else {
                    side.stopAtLimit()
                    continue
                }
                entries.append(entry)
                remaining -= length
                side.includeChildren(of: entry)
            }
        }

        try Task.checkCancellation()
        for side in sides {
            guard try validate(side.root) == side.rootStamp else { throw CopilotAnalysisError.stale }
        }
        let ordered = entries.sorted {
            if $0.isTarget != $1.isTarget { return !$0.isTarget }
            return orderedBefore($0.relativePath, $1.relativePath)
        }.enumerated().map { index, item in
            CopilotInventoryEntry(id: index + 1, isTarget: item.isTarget, relativePath: item.relativePath,
                                  url: item.url, stamp: item.stamp)
        }
        return CopilotInventory(request: request, sourceStamp: source.rootStamp,
                                destinationStamp: sides.count == 2 ? sides[1].rootStamp : nil,
                                entries: ordered, skipped: sides.reduce(0) { $0 + $1.skipped },
                                truncated: sides.contains(where: \.truncated))
    }

    private static func orderedBefore(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.lowercased()
        let right = rhs.lowercased()
        return left == right ? lhs.utf8.lexicographicallyPrecedes(rhs.utf8) : left < right
    }

    private enum InventoryError: LocalizedError {
        case root, scope, identical

        var errorDescription: String? {
            switch self {
            case .root: return String(localized: "Choose an accessible local folder without links or protected names.")
            case .scope: return String(localized: "Check the selected folders and marked items.")
            case .identical: return String(localized: "Source and destination folders are identical")
            }
        }
    }

    private struct Frame {
        let folder: URL
        let path: String
        let stamp: CopilotFileStamp
        var remaining: ArraySlice<CopilotInventoryEntry>?
    }

    /// One independent inspection budget per panel. Rotate open lists so a
    /// directory with many siblings cannot consume all slots before its children.
    private final class Walker {
        let root: URL
        let rootStamp: CopilotFileStamp
        let target: Bool
        private let recursive: Bool
        private let selection: [FileItem]
        private var pending: [Frame]
        private var inspected = 0
        private(set) var skipped = 0
        private(set) var truncated = false
        var done: Bool { pending.isEmpty }

        init(root: URL, target: Bool, recursive: Bool, selection: [FileItem]) throws {
            let stamp = try validate(root)
            guard stamp.isDirectory else { throw InventoryError.root }
            self.root = root
            rootStamp = stamp
            self.target = target
            self.recursive = recursive
            self.selection = selection
            pending = [Frame(folder: root, path: "", stamp: stamp)]
        }

        func stopAtLimit() {
            pending.removeAll()
            truncated = true
        }

        func includeChildren(of entry: CopilotInventoryEntry) {
            guard recursive, entry.isDirectory else { return }
            guard entry.url.pathComponents.count <= maxDepth else {
                truncated = true
                return
            }
            pending.append(Frame(folder: entry.url, path: entry.relativePath, stamp: entry.stamp))
        }

        func next() throws -> CopilotInventoryEntry? {
            while !pending.isEmpty {
                try Task.checkCancellation()
                var frame = pending.removeFirst()
                if frame.remaining == nil {
                    if inspected >= maxInspected {
                        truncated = true
                        continue
                    }
                    do {
                        frame.remaining = try read(frame)[...]
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch is CopilotAnalysisError {
                        throw CopilotAnalysisError.stale
                    } catch {
                        guard !frame.path.isEmpty else { throw InventoryError.root }
                        skipped += 1
                        continue
                    }
                }
                guard let next = frame.remaining?.popFirst() else { continue }
                if frame.remaining?.isEmpty == false { pending.append(frame) }
                return next
            }
            return nil
        }

        /// A descriptor and readdir bound the work even when a folder holds
        /// millions of entries. Do not materialize an entire Foundation listing.
        private func read(_ frame: Frame) throws -> [CopilotInventoryEntry] {
            let path = try checkedPath(frame.folder)
            let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard descriptor >= 0 else { throw InventoryError.root }
            guard let stream = fdopendir(descriptor) else {
                close(descriptor)
                throw InventoryError.root
            }
            defer { closedir(stream) }
            try checkFolder(descriptor, frame)
            let items: [CopilotInventoryEntry]
            if frame.path.isEmpty && !selection.isEmpty {
                items = try marked(in: frame, descriptor: descriptor)
            } else {
                items = try children(in: frame, descriptor: descriptor, stream: stream)
            }
            try checkFolder(descriptor, frame)
            let counts = Dictionary(grouping: items, by: { $0.relativePath.lowercased() })
            return items.filter {
                guard counts[$0.relativePath.lowercased()]?.count == 1 else {
                    skipped += 1
                    return false
                }
                return true
            }.sorted {
                if recursive, $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return orderedBefore($0.relativePath, $1.relativePath)
            }
        }

        private func checkFolder(_ descriptor: Int32, _ frame: Frame) throws {
            var info = stat()
            var volume = statfs()
            guard fstat(descriptor, &info) == 0, fstatfs(descriptor, &volume) == 0,
                  volume.f_flags & UInt32(MNT_LOCAL) != 0, info.st_dev == rootStamp.identity.device,
                  try CopilotFileStamp(info) == frame.stamp, try CopilotFileStamp(frame.folder) == frame.stamp else {
                throw CopilotAnalysisError.stale
            }
        }

        /// A selection is resolved by name in the approved root. Never look up
        /// an unrelated user-supplied path, and never fall back to the cursor.
        private func marked(in frame: Frame, descriptor: Int32) throws -> [CopilotInventoryEntry] {
            let parent = try checkedPath(frame.folder)
            var accepted: [CopilotInventoryEntry] = []
            for item in selection {
                try Task.checkCancellation()
                guard inspectMore(accepted.count) else { break }
                guard !item.isHidden, !item.isRecursiveSearchResult, item.kind == .directory || item.kind == .regularFile,
                      item.url.isFileURL, item.url.host?.isEmpty != false, item.url.lastPathComponent == item.name,
                      (try? checkedPath(item.url.deletingLastPathComponent())) == parent,
                      let inode = item.listedInode, let entry = child(item.name, in: frame, descriptor: descriptor, inode: inode),
                      entry.isDirectory == (item.kind == .directory) else {
                    skipped += 1
                    continue
                }
                accepted.append(entry)
            }
            return accepted
        }

        private func children(in frame: Frame, descriptor: Int32,
                              stream: UnsafeMutablePointer<DIR>) throws -> [CopilotInventoryEntry] {
            var accepted: [CopilotInventoryEntry] = []
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let item = readdir(stream) else {
                    guard errno == 0 else { throw InventoryError.root }
                    break
                }
                let length = Int(item.pointee.d_namlen)
                let name = withUnsafeBytes(of: &item.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                if name == "." || name == ".." { continue }
                guard inspectMore(accepted.count) else { break }
                guard let name, let entry = child(name, in: frame, descriptor: descriptor, inode: item.pointee.d_ino) else {
                    skipped += 1
                    continue
                }
                accepted.append(entry)
            }
            return accepted
        }

        private func inspectMore(_ collected: Int) -> Bool {
            guard inspected < maxInspected, collected <= maxEntries else {
                truncated = true
                return false
            }
            inspected += 1
            return true
        }

        private func child(_ name: String, in frame: Frame, descriptor: Int32, inode: UInt64) -> CopilotInventoryEntry? {
            guard allowedName(name) else { return nil }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == rootStamp.identity.device, info.st_ino == inode,
                  let stamp = try? CopilotFileStamp(info) else { return nil }
            let url = frame.folder.appendingPathComponent(name, isDirectory: stamp.isDirectory)
            guard (try? checkMetadata(url, info: info, expectedName: name)) != nil else { return nil }
            let relative = frame.path.isEmpty ? name : frame.path + "/" + name
            return CopilotInventoryEntry(id: maxEntries, isTarget: target, relativePath: relative, url: url, stamp: stamp)
        }
    }

    /// The local summary contains only admitted entries. Skipped names and
    /// absolute paths are never used as examples.
    static func summary(_ inventory: CopilotInventory) -> String {
        var lines: [String] = []
        if inventory.truncated {
            lines.append(String(localized: "Partial result. The inventory limit was reached."))
        }
        let label: String
        switch inventory.request.scope {
        case .selection: label = String(localized: "Selection")
        case .both: label = String(localized: "Source")
        case .folder, .active: label = String(localized: "Folder")
        }
        lines += describe(inventory.entries.filter { !$0.isTarget }, folder: inventory.request.source, label: label)
        if let destination = inventory.request.destination {
            lines += describe(inventory.entries.filter(\.isTarget), folder: destination, label: String(localized: "Other panel"))
        }
        if inventory.skipped > 0 {
            lines.append(inventory.skipped == 1 ? String(localized: "1 entry skipped.")
                         : String(localized: "\(inventory.skipped) entries skipped."))
        }
        lines.append(String(localized: "Based on names and metadata only. File contents were not read."))
        return lines.joined(separator: "\n")
    }

    private static func describe(_ entries: [CopilotInventoryEntry], folder: URL, label: String) -> [String] {
        let files = entries.filter { !$0.isDirectory }
        let folders = entries.filter(\.isDirectory)
        let bytes = files.reduce(Int64.zero) { count, entry in
            let (total, overflow) = count.addingReportingOverflow(entry.size)
            return overflow ? Int64.max : total
        }
        let fileText = files.count == 1 ? String(localized: "1 file") : String(localized: "\(files.count) files")
        let folderText = folders.count == 1 ? String(localized: "1 folder") : String(localized: "\(folders.count) folders")
        let title = String(localized: "\(label) “\(folder.lastPathComponent)”")
        var lines = ["\(title) · \(fileText) (\(ByteCountFormatter.fileSize(bytes))) · \(folderText)"]
        let types = Dictionary(grouping: files, by: { $0.url.pathExtension.uppercased() })
            .sorted { lhs, rhs in lhs.value.count == rhs.value.count ? lhs.key < rhs.key : lhs.value.count > rhs.value.count }
            .prefix(4)
        if !types.isEmpty {
            let counts = types.map { key, group in
                let name = key.isEmpty ? String(localized: "No extension") : key
                return "\(group.count) × \(name)"
            }
            lines.append(String(localized: "File types · \(counts.joined(separator: ", "))"))
        }
        var seen = Set<String>()
        let candidates = Array(folders.prefix(2)) + types.compactMap { $0.value.first } + files
        let examples = candidates.map(\.url.lastPathComponent).filter { seen.insert($0).inserted }.prefix(5)
        if !examples.isEmpty {
            lines.append(String(localized: "Examples · \(examples.joined(separator: ", "))"))
        }
        return lines
    }
}
