import Darwin
import Foundation

/// A directory approved in a preview. Reopening its path for a write after an
/// async hand-off could follow a replacement folder or a new symbolic link.
final class CopilotDirectory: Sendable {
    let descriptor: Int32
    let identity: DirectoryWatcher.Identity
    let url: URL

    init(_ url: URL, expected: DirectoryWatcher.Identity? = nil) throws {
        guard url.isFileURL, !url.path.utf8.contains(0), url.host?.isEmpty != false else { throw CopilotDirect.unsafe }
        let handle = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard handle >= 0 else { throw CopilotDirect.stale }
        var entry = stat()
        var volume = statfs()
        guard fstat(handle, &entry) == 0, fstatfs(handle, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(handle)
            throw CopilotDirect.unsafe
        }
        let opened = DirectoryWatcher.Identity(device: entry.st_dev, inode: entry.st_ino)
        guard expected == nil || expected == opened else {
            close(handle)
            throw CopilotDirect.stale
        }
        self.url = url
        descriptor = handle
        identity = opened
    }

    /// Check that the selected folder is still displayed at its original path.
    /// The write itself goes through the descriptor even after this check.
    func check() throws {
        try Task.checkCancellation()
        var entry = stat()
        guard lstat(url.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFDIR,
              entry.st_dev == identity.device, entry.st_ino == identity.inode else { throw CopilotDirect.stale }
    }

    deinit { close(descriptor) }
}

/// Local operations on the exact names approved in the preview or standard dialog.
/// No new path, suffix, overwrite decision or automatic retry at execution time.
enum CopilotDirect {
    fileprivate static var stale: FileOperationError {
        FileOperationError(message: String(localized: "The files or panels changed. Request a new preview."))
    }

    fileprivate static var unsafe: FileOperationError {
        FileOperationError(message: String(localized:
            "Choose regular files or folders in the current list. Links and packages are excluded."))
    }

    /// A pure calculation for the preview. Keep the full name of a single source,
    /// including its extension, so document.pdf and document.txt have distinct targets.
    static func zipTarget(sources: [URL], sourceDirectory: URL, destination: URL) throws -> URL {
        guard let first = sources.first else { throw ArchiveError(message: String(localized: "No items selected to compress.")) }
        guard sourceDirectory.isFileURL, destination.isFileURL, sources.allSatisfy(\.isFileURL) else { throw unsafe }
        let base = (sources.count == 1 ? first : sourceDirectory).lastPathComponent
        let name = base + ".zip"
        guard !base.isEmpty, base != ".", base != "..", !name.contains("/"), name.utf8.count <= 255,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else {
            throw FileOperationError(message: String(localized: "Invalid destination name: “\(name)”"))
        }
        return destination.appendingPathComponent(name, isDirectory: false)
    }

    /// Reject occupied names, including dangling links. This early check is only
    /// for the preview. mkdirat and the exclusive archive rename enforce the rule.
    static func requireAvailable(_ target: URL) throws {
        guard target.isFileURL, !target.path.utf8.contains(0) else { throw unsafe }
        var entry = stat()
        if lstat(target.path, &entry) == 0 {
            throw POSIXFileSystemError(code: EEXIST, message: target.lastPathComponent)
        }
        let reason = errno
        guard reason == ENOENT else { throw POSIXFileSystemError(code: reason, message: target.lastPathComponent) }
    }

    static func createFolder(name: String, directory: URL, directoryID: DirectoryWatcher.Identity? = nil) throws {
        try Task.checkCancellation()
        guard CopilotParser.validFolderName(name) else {
            throw FileOperationError(message: String(localized: "Invalid destination name: “\(name)”"))
        }
        let folder = try CopilotDirectory(directory, expected: directoryID)
        defer { withExtendedLifetime(folder) {} }
        try folder.check()
        guard mkdirat(folder.descriptor, name, 0o777) == 0 else {
            throw POSIXFileSystemError(code: errno, message: String(localized: "The folder “\(name)” could not be created"))
        }
    }

    static func pack(sources: [URL], sourceDirectory: URL, target: URL,
                     sourceID: DirectoryWatcher.Identity? = nil, destinationID: DirectoryWatcher.Identity? = nil,
                     customName: Bool = false, checkSources: (@Sendable () throws -> Void)? = nil,
                     beforePublish: (() throws -> Void)? = nil) async throws {
        try Task.checkCancellation()
        let destination = target.deletingLastPathComponent()
        guard !sources.isEmpty, target.isFileURL else { throw unsafe }
        if customName {
            guard CopilotParser.validFolderName(target.lastPathComponent), target.pathExtension.lowercased() == "zip" else {
                throw unsafe
            }
        } else {
            let expected = try zipTarget(sources: sources, sourceDirectory: sourceDirectory, destination: destination)
            guard target.path.utf8.elementsEqual(expected.path.utf8) else { throw stale }
        }
        let source = try CopilotDirectory(sourceDirectory, expected: sourceID)
        let output = try CopilotDirectory(destination, expected: destinationID)
        guard source.identity != output.identity else {
            throw FileOperationError(message: String(localized: "Source and destination folders are identical"))
        }
        try requireAvailable(target)
        let captured = try verify(sources, in: source, destination: output)
        try checkSources?()
        try await ArchiveService.pack(items: sources, to: target, exclusiveDirectory: output.descriptor) {
            try beforePublish?()
            try checkSources?()
            let current = try verify(sources, in: source, destination: output)
            guard current == captured else { throw stale }
        }
    }

    /// Include the pinned folder's change time. Its name can point elsewhere
    /// while tar runs and be restored before we check the selected rows again.
    private static func verify(_ sources: [URL], in source: CopilotDirectory,
                               destination: CopilotDirectory) throws -> [CopilotFileStamp] {
        try source.check()
        try destination.check()
        var folder = stat()
        guard fstat(source.descriptor, &folder) == 0 else { throw stale }
        var stamps = [try CopilotFileStamp(folder)]
        var seenParent: URL?
        for url in sources {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  !name.utf8.contains(0) else { throw unsafe }
            let parent = url.deletingLastPathComponent()
            if seenParent != parent {
                _ = try CopilotDirectory(parent, expected: source.identity)
                seenParent = parent
            }
            var item = stat()
            guard fstatat(source.descriptor, name, &item, AT_SYMLINK_NOFOLLOW) == 0,
                  item.st_dev == source.identity.device else { throw stale }
            let kind = item.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else { throw unsafe }
            if kind == S_IFDIR {
                guard (try url.resourceValues(forKeys: [.isPackageKey])).isPackage != true else { throw unsafe }
                guard !FileOperationService().isDirectory(destination.url, withinOrEqualTo: url) else {
                    throw ArchiveError(message: String(localized: "Choose a ZIP destination outside the selected folders."))
                }
            }
            stamps.append(try CopilotFileStamp(item))
        }
        return stamps
    }
}

extension AppViewModel {
    func copilotCreateFolder(name: String, directory: URL, directoryID: DirectoryWatcher.Identity? = nil) {
        guard !commandsBlockedBySheet, !isDeepCompareActive, !refuseWhileFileOperationActive() else { return }
        guard activePanel.currentURL == directory, CopilotParser.validFolderName(name) else {
            statusMessage = CopilotDirect.stale.localizedDescription
            return
        }
        let target = directory.appendingPathComponent(name, isDirectory: true)
        runAsyncOperation(kind: .createFolder, destinationName: directory.lastPathComponent, operation: { _ in
            try CopilotDirect.createFolder(name: name, directory: directory, directoryID: directoryID)
            return 1
        }, successMessage: { _ in String(localized: "Folder created: \(name)") }, completion: { [weak self] in
            self?.reloadPanels(showing: directory, focusURL: target)
        })
    }

    func copilotCreateZIP(sources: [URL], sourceDirectory: URL, target: URL, sourceID: DirectoryWatcher.Identity? = nil,
                          destinationID: DirectoryWatcher.Identity? = nil, customName: Bool = false,
                          searchArchive: CopilotSearchArchive? = nil,
                          finished: ((String, URL?) -> Void)? = nil,
                          checkSources: (@Sendable () throws -> Void)? = nil) {
        guard !commandsBlockedBySheet, !isDeepCompareActive, !refuseWhileFileOperationActive() else { return }
        let destination = target.deletingLastPathComponent()
        guard activePanel.currentURL == sourceDirectory, inactivePanel.currentURL.path == destination.path else {
            statusMessage = CopilotDirect.stale.localizedDescription
            return
        }
        let name = target.lastPathComponent
        var published: URL?
        runAsyncOperation(kind: .compress, destinationName: destination.lastPathComponent, operation: { progress in
            await progress(OperationProgress(currentItem: 1, totalItems: 1, itemName: name, bytesDone: 0, bytesTotal: nil))
            if let searchArchive {
                guard let destinationID, let checkSources else { throw CopilotFailure.unsafe }
                try await searchArchive.pack(to: target, destinationID: destinationID, check: checkSources)
            } else {
                try await CopilotDirect.pack(sources: sources, sourceDirectory: sourceDirectory, target: target,
                                             sourceID: sourceID, destinationID: destinationID, customName: customName,
                                             checkSources: checkSources)
            }
            return sources.count
        }, successMessage: {
            published = target
            return String(localized: "\($0) items compressed → \(name)")
        }, completion: { [weak self] in
            // The operation has just set its final status, including a failure or cancellation.
            guard let self else { return }
            finished?(self.statusMessage, published)
            self.reloadPanels(showing: destination, focusURL: target)
        })
    }
}
