import Darwin
import Foundation

/// A queued transfer refers to a particular entry, even after a progress or
/// conflict callback. Read fresh attributes without following the last link.
/// Keep lookup errors per item so a bad source cannot discard the rest of a batch.
struct TransferSource: Sendable {
    typealias Approval = @Sendable (URL, stat) -> Bool

    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let kind: mode_t
        let born: time_t
        let birthNanos: Int
        let size: off_t
        let modified: time_t
        let modificationNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            kind = info.st_mode & S_IFMT
            born = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
            // A merge changes the source directory as it drains it. Only
            // regular files need a data revision in addition to entry identity.
            size = kind == S_IFREG ? info.st_size : 0
            modified = kind == S_IFREG ? info.st_mtimespec.tv_sec : 0
            modificationNanos = kind == S_IFREG ? info.st_mtimespec.tv_nsec : 0
        }
    }

    let url: URL
    let name: String
    private let expected: Result<Stamp, Error>
    private let approval: Approval?
    private(set) var plannedChildren: [TransferSource]?

    init(_ item: FileItem, approval: Approval? = nil) {
        self.init(item.url, name: item.name, inode: item.listedInode, approval: approval)
    }

    init(_ url: URL, name: String? = nil, inode: ino_t? = nil, approval: Approval? = nil) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.approval = approval
        expected = Result {
            try Task.checkCancellation()
            let info = try Self.read(url)
            guard inode == nil || inode == info.st_ino, approval?(url, info) != false else { throw Self.changed }
            return Stamp(info)
        }
    }

    private static var changed: FileOperationError {
        FileOperationError(message: String(localized: "The source has changed. Check the original and select it again."))
    }

    private static func read(_ url: URL) throws -> stat {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw Self.changed }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info
    }

    /// Retain the approved tree for Copilot. When no preview exists, capture
    /// all siblings before the first one can trigger a suspension.
    func children(_ urls: [URL]) -> [TransferSource] {
        urls.map { TransferSource($0, approval: approval) }
    }

    /// A draining move changes the parent timestamps, but must keep the same directory.
    @discardableResult
    func check(draining: Bool = false) throws -> stat {
        let stamp = try expected.get()
        let info = try Self.read(url)
        guard Stamp(info) == stamp else { throw Self.changed }
        if draining && stamp.kind == S_IFDIR { return info }
        guard approval?(url, info) != false else { throw Self.changed }
        return info
    }

    /// Validate the open file as well as its path on the chunked copy path.
    func check(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, try Stamp(info) == expected.get(),
              approval?(url, info) != false else { throw Self.changed }
    }

    /// A fast folder rename also moves every descendant. Validate Copilot's
    /// approval for each one. For a cross-volume move keep the same entries
    /// through staging and source cleanup, including newly empty directories.
    func moveTree(onSameVolume: Bool, using files: FileManager) throws -> TransferSource {
        try Task.checkCancellation()
        guard !onSameVolume || approval != nil else { return self }
        let info = try check()
        guard info.st_mode & S_IFMT == S_IFDIR else { return self }
        let urls = try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        var tree = self
        let entries = try children(urls).map { try $0.moveTree(onSameVolume: onSameVolume, using: files) }
        if !onSameVolume { tree.plannedChildren = entries }
        return tree
    }

    /// The staged copy and the cleanup must use the very same child list.
    /// Compare actual name bytes as well as each child's identity.
    func checkTree(using files: FileManager) throws {
        try Task.checkCancellation()
        try check()
        guard let plannedChildren else { return }
        let names = try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        guard names.count == plannedChildren.count,
              Set(names.map { Data($0.lastPathComponent.utf8) }) == Set(plannedChildren.map { Data($0.name.utf8) })
        else { throw Self.changed }
        for child in plannedChildren { try child.checkTree(using: files) }
    }
}
