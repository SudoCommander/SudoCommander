import Foundation

/// Metadata of a local or remote entry shown in the conflict dialog.
///
/// A display snapshot, never authorization to overwrite a subsequently changed
/// entry. Non-file URLs must never be looked up in the local filesystem.
struct ConflictItemMetadata: Equatable, Sendable {
    /// Whether the entry counts as a folder.
    ///
    /// A link to a folder counts too: locally with `followingLocalDirectoryLinks`,
    /// remotely always. `isSymbolicLink` stays `true` for such a link.
    let isDirectory: Bool
    let isSymbolicLink: Bool
    /// Size in bytes; `nil` for directories.
    let size: Int64?
    let modificationDate: Date?
    /// Whether the entry's volume has a Trash; always `false` for remote entries.
    let hasTrash: Bool

    /// Reads the metadata of a local file URL or a remote (`sftp://`) URL.
    ///
    /// - Parameters:
    ///   - url: The entry to inspect.
    ///   - remoteService: Service for remote lookups; `nil` uses the shared instance.
    ///   - followingLocalDirectoryLinks: Whether a local symlink to a directory counts
    ///     as a directory (matches remote uploads, which follow directory sources).
    /// - Throws: `CancellationError` if the task is cancelled; `CocoaError`
    ///   `.fileReadUnsupportedScheme` for a URL that is neither local nor a valid remote URL, or
    ///   `.fileReadNoSuchFile` if the remote entry does not exist; errors from reading
    ///   local attributes or from the remote lookup (e.g. ``RemoteOperationError``)
    ///   are rethrown.
    static func read(at url: URL, remoteService: RemoteFileService? = nil,
                     followingLocalDirectoryLinks: Bool = false) async throws -> Self {
        try Task.checkCancellation()
        if url.isFileURL {
            let task = Task.detached { try local(at: url, followingDirectoryLinks: followingLocalDirectoryLinks) }
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return result
        }
        guard RemoteLocation.isRemote(url), let host = RemoteLocation.endpoint(for: url) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let service = remoteService ?? .shared
        guard let result = try await service.entryMetadata(host: host, path: RemoteLocation.remotePath(for: url)) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try Task.checkCancellation()
        return result
    }

    private static func local(at url: URL, followingDirectoryLinks: Bool) throws -> Self {
        let manager = FileManager.default
        let attrs = try manager.attributesOfItem(atPath: url.path)
        let isLink = attrs[.type] as? FileAttributeType == .typeSymbolicLink
        var isDir: ObjCBool = false
        _ = manager.fileExists(atPath: url.path, isDirectory: &isDir)
        // Local copies preserve symlink entries; remote SCP uploads follow
        // directory sources. The dialog must match that operation's semantics.
        let directory = attrs[.type] as? FileAttributeType == .typeDirectory
            || (followingDirectoryLinks && isLink && isDir.boolValue)
        return Self(isDirectory: directory, isSymbolicLink: isLink,
                    size: directory ? nil : (attrs[.size] as? NSNumber)?.int64Value,
                    modificationDate: attrs[.modificationDate] as? Date,
                    hasTrash: TrashAvailability.volumeHasTrash(for: url, fileManager: manager))
    }

    /// Builds the POSIX shell script that prints the metadata of the remote entry at `path`.
    ///
    /// Output is one line "kind<TAB>size<TAB>mtime"; exit status 44 means the
    /// entry does not exist. Kinds: `d` folder, `D` link to a folder, `l` other
    /// link, `f` regular file, `o` anything else. Size and time are the entry's
    /// own; a link is not followed. Supports GNU and BSD `stat`.
    static func remoteCommand(path: String) -> String {
        """
        set -eu
        LC_ALL=C; export LC_ALL
        entry=\(RemoteLocation.shellQuote(path))
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then exit 44; fi
        if [ -L "$entry" ]; then
          if [ -d "$entry" ]; then kind=D; else kind=l; fi
        elif [ -d "$entry" ]; then kind=d
        elif [ -f "$entry" ]; then kind=f
        else kind=o
        fi
        printf '%s\\t' "$kind"
        if stat -c '%s' -- "$entry" >/dev/null 2>&1; then
          stat -c '%s\t%.9Y' -- "$entry"
        else
          stat -f '%z\t%.9Fm' "$entry"
        fi
        """
    }

    /// Parses the output of the `remoteCommand(path:)` script.
    ///
    /// - Parameters:
    ///   - data: The raw script output.
    ///   - path: The remote path, used only in the error message.
    /// - Throws: ``RemoteOperationError`` if the output is not exactly one valid
    ///   "kind<TAB>size<TAB>mtime" line.
    static func parseRemote(_ data: Data, path: String) throws -> Self {
        let invalid = RemoteOperationError(message: String(localized: "Invalid remote entry metadata: \(path)"))
        guard let text = String(data: data, encoding: .utf8), text.hasSuffix("\n") else { throw invalid }
        let fields = text.dropLast().split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 3, ["d", "D", "f", "l", "o"].contains(fields[0]),
              let size = Int64(fields[1]), size >= 0,
              let time = Double(fields[2]), time.isFinite else { throw invalid }
        let directory = fields[0] == "d" || fields[0] == "D"
        return Self(isDirectory: directory, isSymbolicLink: fields[0] == "l" || fields[0] == "D",
                    size: directory ? nil : size, modificationDate: Date(timeIntervalSince1970: time), hasTrash: false)
    }
}
