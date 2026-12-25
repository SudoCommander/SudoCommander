import Darwin
import Foundation

/// A completed Copilot search can span several folders. Pin every component
/// beneath the active root. Never pass a recursive hit to a panel command.
struct CopilotSearchArchive: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let path: [String]
        let stamp: CopilotFileStamp
        let parents: [DirectoryWatcher.Identity]
    }

    private let source: URL
    private let sourceID: DirectoryWatcher.Identity
    private let entries: [Entry]

    init(items: [FileItem], source: URL, sourceID: DirectoryWatcher.Identity) throws {
        guard !items.isEmpty else { throw CopilotFailure.empty }
        let root = try CopilotDirectory(source, expected: sourceID)
        self.source = source
        self.sourceID = sourceID
        var seen = Set<String>()
        entries = try items.map { item in
            try Task.checkCancellation()
            let path = try Self.components(of: item, under: source)
            guard seen.insert(path.joined(separator: "/")).inserted else { throw CopilotFailure.unsafe }
            let entry = try Self.inspect(path, in: root)
            guard item.listedInode == entry.stamp.identity.inode, item.size == entry.stamp.size,
                  let date = item.modificationDate, abs(date.timeIntervalSince(entry.stamp.modified)) < 0.000_001 else {
                throw CopilotFailure.stale
            }
            return entry
        }
        try root.check()
    }

    private static func components(of item: FileItem, under root: URL) throws -> [String] {
        let prefix = root.standardizedFileURL.pathComponents
        let full = item.url.standardizedFileURL.pathComponents
        let parts = Array(full.dropFirst(prefix.count))
        guard item.kind == .regularFile, !item.isParentEntry, item.url.isFileURL, item.url.host?.isEmpty != false,
              full.starts(with: prefix, by: { $0.utf8.elementsEqual($1.utf8) }),
              let last = parts.last, last.utf8.elementsEqual(item.name.utf8),
              parts.allSatisfy(safeComponent) else { throw CopilotFailure.unsafe }
        return parts
    }

    private static func safeComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { return false }
        // A joiner inside a single compound emoji is part of that visible character.
        // Never allow standalone formatting, direction overrides or embedded controls.
        return name.allSatisfy { character in
            let scalars = character.unicodeScalars
            return scalars.allSatisfy { scalar in
                if scalar.value == 0x200D {
                    return scalars.first?.properties.isEmoji == true && scalars.last != scalar
                        && scalars.filter { $0.properties.isEmoji }.count >= 2
                }
                return scalar.properties.generalCategory != .format && !CharacterSet.controlCharacters.contains(scalar)
            }
        }
    }

    /// The preview only inspects metadata. The file is opened for reading
    /// after approval, relative to the same checked parent, without following links.
    private static func inspect(_ path: [String], in root: CopilotDirectory,
                                copy entry: Entry? = nil, to staging: URL? = nil) throws -> Entry {
        guard let name = path.last else { throw CopilotFailure.unsafe }
        var parent = root.descriptor
        defer { if parent != root.descriptor { close(parent) } }
        var parents: [DirectoryWatcher.Identity] = []
        var url = root.url
        for part in path.dropLast() {
            try Task.checkCancellation()
            let next = openat(parent, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw CopilotFailure.stale }
            if parent != root.descriptor { close(parent) }
            parent = next
            url.appendPathComponent(part, isDirectory: true)
            var directory = stat()
            guard fstat(parent, &directory) == 0, directory.st_dev == root.identity.device,
                  directory.st_flags & UInt32(SF_DATALESS) == 0,
                  (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else { throw CopilotFailure.unsafe }
            parents.append(try CopilotFileStamp(directory).identity)
        }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == root.identity.device, info.st_flags & UInt32(SF_DATALESS) == 0 else { throw CopilotFailure.unsafe }
        let current = Entry(path: path, stamp: try CopilotFileStamp(info), parents: parents)
        if let entry, let staging {
            guard current == entry else { throw CopilotFailure.stale }
            let input = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard input >= 0 else { throw CopilotFailure.stale }
            let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? file.close() }
            guard fstat(input, &info) == 0, try CopilotFileStamp(info) == entry.stamp else { throw CopilotFailure.stale }
            try copyFile(file, entry: entry, mode: info.st_mode, to: staging)
            guard fstat(input, &info) == 0, try CopilotFileStamp(info) == entry.stamp else { throw CopilotFailure.stale }
        }
        return current
    }

    private static func copyFile(_ input: FileHandle, entry: Entry, mode: mode_t, to staging: URL) throws {
        let target = staging.appendingPathComponent(entry.path.joined(separator: "/"), isDirectory: false)
        let descriptor = open(target.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXFileSystemError(code: errno, message: target.lastPathComponent) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        var remaining = entry.stamp.size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let block = try input.read(upToCount: Int(min(remaining, 1_048_576))), !block.isEmpty else {
                throw CopilotFailure.stale
            }
            try output.write(contentsOf: block)
            remaining -= Int64(block.count)
        }
        // Keep executable bits, without carrying privileged mode bits into the archive.
        guard fchmod(descriptor, (mode & 0o777) | 0o400) == 0 else {
            throw POSIXFileSystemError(code: errno, message: target.lastPathComponent)
        }
        try output.close()
        try FileManager.default.setAttributes([.modificationDate: entry.stamp.modified], ofItemAtPath: target.path)
    }

    /// Keep the ordinary single-folder ZIP service and its exclusive publish.
    /// Only approved files are staged. Equal basenames keep their relative folders.
    func pack(to target: URL, destinationID: DirectoryWatcher.Identity, check: @escaping @Sendable () throws -> Void) async throws {
        let root = try CopilotDirectory(source, expected: sourceID)
        let output = try CopilotDirectory(target.deletingLastPathComponent(), expected: destinationID)
        guard root.identity != output.identity, target.pathExtension.lowercased() == "zip",
              CopilotParser.validFolderName(target.lastPathComponent) else { throw CopilotFailure.unsafe }
        try CopilotDirect.requireAvailable(target)
        try check()
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(stage.path, 0o700) == 0 else { throw POSIXFileSystemError(code: errno, message: target.lastPathComponent) }
        defer { try? FileManager.default.removeItem(at: stage) }
        var directories = Set<Data>()
        for entry in entries {
            try Task.checkCancellation()
            // Distinct spellings on a case-sensitive source must never merge on a
            // case-insensitive staging volume. Only reuse folders we created byte-for-byte.
            var parent = stage
            for name in entry.path.dropLast() {
                parent.appendPathComponent(name, isDirectory: true)
                if directories.insert(Data(parent.path.utf8)).inserted && mkdir(parent.path, 0o755) != 0 {
                    throw POSIXFileSystemError(code: errno, message: name)
                }
            }
            _ = try Self.inspect(entry.path, in: root, copy: entry, to: stage)
        }
        let items = Set(entries.compactMap { $0.path.first }).sorted().map { stage.appendingPathComponent($0) }
        try await ArchiveService.pack(items: items, to: target, exclusiveDirectory: output.descriptor) {
            try check()
            try root.check()
            try output.check()
            for entry in entries {
                try Task.checkCancellation()
                guard try Self.inspect(entry.path, in: root) == entry else { throw CopilotFailure.stale }
            }
        }
    }
}
