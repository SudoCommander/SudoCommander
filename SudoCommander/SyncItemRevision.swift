import Darwin
import Foundation

/// A sync preview represents specific versions on disk, including unselected conflicts.
/// Access time is deliberately excluded. Reading a file may change it.
struct SyncItemRevision: Equatable {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// Keep nanoseconds even when two dates would round to the same Foundation Date.
    struct Metadata: Equatable {
        let identity: Identity
        let kind: SyncEntry.Kind
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanos: Int
        let changedSeconds: time_t
        let changedNanos: Int
        let link: Data?

        init(at url: URL) throws {
            let info = try SyncItemRevision.attributes(at: url)
            identity = Identity(info)
            switch info.st_mode & S_IFMT {
            case S_IFDIR: kind = .directory
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .symlink
            default: kind = .special
            }
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
            link = kind == .symlink ? try POSIXFileSystem.linkTargetBytes(at: url) : nil
        }

        var modificationDate: Date {
            Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanos) / 1_000_000_000)
        }
    }

    let metadata: Metadata
    /// Only populated for folders acted on as a whole. Shared folders are planned per child.
    var children: [String: SyncItemRevision] = [:]

    init(at url: URL) throws {
        metadata = try Metadata(at: url)
    }

    fileprivate static func attributes(at url: URL) throws -> stat {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return info
        }
    }

    /// Diagnose a failed regular-file copy without following a link to its target.
    /// Pin the scanned parent first, including when macOS abbreviates /private/var as /var.
    fileprivate func readPermissionDenied(at url: URL, parent: Identity) -> Bool {
        guard metadata.kind == .file else { return false }
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, Identity(info) == parent,
              (try? matches(url, recursive: false)) == true else { return false }
        let file = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if file >= 0 {
            close(file)
            return false
        }
        let code = errno
        return (code == EACCES || code == EPERM) && (try? matches(url, recursive: false)) == true
    }

    /// Check descendants without following links. Recheck the directory itself after
    /// walking it so additions or removals during the walk also invalidate the preview.
    func matches(_ url: URL, recursive: Bool) throws -> Bool {
        try Task.checkCancellation()
        guard try Metadata(at: url) == metadata else { return false }
        guard recursive, metadata.kind == .directory else { return true }
        let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        var count = 0
        for child in urls where !DirectorySynchronizer.isOwnArtifact(named: child.lastPathComponent) {
            guard let expected = children[child.lastPathComponent], try expected.matches(child, recursive: true) else { return false }
            count += 1
        }
        return try count == children.count && Metadata(at: url) == metadata
    }
}

extension SyncEntry {
    /// Foundation can blame the destination folder when the source denied a read.
    /// Retain the original diagnostic unless the scanned source confirms that denial.
    func copyError(_ error: Error, source url: URL) -> Error {
        guard let failure = error as? CocoaError,
              failure.code == .fileReadNoPermission || failure.code == .fileWriteNoPermission else { return error }
        let fromLeft = direction == .leftToRight
        guard let source = fromLeft ? leftItem : rightItem, let parents,
              source.readPermissionDenied(at: url, parent: fromLeft ? parents.left : parents.right) else { return error }
        return FileOperationError(message: String(localized: "No permission to read the source file “\(url.lastPathComponent)”."))
    }
}

/// Sibling operations change directory dates. Only their identity must stay stable.
/// This also protects an entry whose counterpart was absent during the scan.
struct SyncParentPair: Equatable {
    let left: SyncItemRevision.Identity
    let right: SyncItemRevision.Identity

    init(left: URL, right: URL) throws {
        self.left = try Self.directory(left)
        self.right = try Self.directory(right)
    }

    private static func directory(_ url: URL) throws -> SyncItemRevision.Identity {
        let info = try SyncItemRevision.attributes(at: url)
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
        return SyncItemRevision.Identity(info)
    }
}
