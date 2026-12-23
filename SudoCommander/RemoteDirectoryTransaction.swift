import Foundation

/// Replaces a remote file or symlink with an uploaded folder in a recoverable, non-atomic way.
///
/// POSIX cannot atomically rename a directory over a file.
/// A missing reply never triggers a rollback: the original snapshot and the fully staged tree
/// are kept instead (ADR 0014).
struct RemoteDirectoryTransaction: Sendable {
    /// One local folder or regular file of the upload plan.
    struct Entry: Sendable {
        /// The local item.
        let source: URL
        /// The path below the upload root; empty for the root itself.
        let relativePath: String
        /// Whether the entry is a folder.
        let directory: Bool
        /// The permission bits to publish (`0o1777` mask for folders, `0o777` for files).
        let mode: UInt32
    }

    /// Runs a script in the remote shell and returns its standard output; throws if the command fails.
    typealias Shell = RemoteFileTransaction.Shell
    /// Copies a local file to the given remote staging path.
    typealias Transfer = @Sendable (URL, String) async throws -> Void
    /// Sends a batch of exact-path SFTP requests.
    typealias Publish = @Sendable ([SFTPRename.Request]) async -> SFTPRename.Outcome

    /// The exact remote path the folder is published to.
    let destination: String
    /// The private remote folder holding the original snapshot and the staged tree.
    let recoveryDirectory: String
    /// The remote folder that receives the staged tree.
    var stagingPath: String { recoveryDirectory + "/tree" }

    /// Creates a transaction with a unique recovery folder in the destination's parent folder.
    ///
    /// - Parameter destination: The absolute remote path of the file or symlink to replace.
    init(destination: String) {
        self.destination = destination
        recoveryDirectory = (RemoteFileService.parentPath(destination) as NSString)
            .appendingPathComponent(".sudocommander-directory-\(UUID().uuidString)")
    }

    /// Uploads a local folder and publishes it in place of the file or symlink at `destination`.
    ///
    /// Snapshots the original entry, stages the tree, probes every SFTP operation the publication
    /// needs, then removes the original and hard-links the staged files into the new folder.
    ///
    /// - Parameters:
    ///   - localURL: The local folder to upload.
    ///   - shell: Runs the preparation, staging, validation and cleanup commands on the host.
    ///   - transfer: Copies one local file to a staging path.
    ///   - publish: Sends the probe and publication request batches.
    /// - Returns: An empty list on success, or one warning if the folder was saved but the recovery data remains.
    /// - Throws: `CocoaError` if `localURL` is not a file URL, `destination` is not a safe mutation path,
    ///   or the local root is not a folder. ``RemoteOperationError`` for a local symlink cycle, an
    ///   unsupported local entry, or a refused SFTP batch that did not touch the original.
    ///   ``RemoteUploadRecoveryError`` if preparation or cleanup fails, or publication was rejected
    ///   or uncertain after the original was retired; ``RemoteUploadInterruption`` instead if the task was
    ///   cancelled at that point. `CancellationError` if the task is cancelled while the original is still in place.
    ///   Errors from the local file system are rethrown; errors from staging `shell` or `transfer`
    ///   calls are rethrown after the staged data was cleaned up.
    func upload(localURL: URL, shell: @escaping Shell, transfer: Transfer, publish: Publish) async throws -> [String] {
        guard localURL.isFileURL, RemoteFileService.isSafeMutationPath(destination) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let planTask = Task.detached { try Self.plan(localURL) }
        let entries = try await withTaskCancellationHandler { try await planTask.value } onCancel: { planTask.cancel() }
        try Task.checkCancellation()
        let mask: UInt32
        do {
            let response = try await shell(prepareScript)
            guard let text = String(data: response, encoding: .utf8), text.hasPrefix("ready:"),
                  let value = UInt32(text.dropFirst(6), radix: 8), value <= 0o777 else { throw CocoaError(.fileReadCorruptFile) }
            mask = value
        } catch { throw recoveryError(error.localizedDescription) }

        do {
            for entry in entries.dropFirst() {
                try Task.checkCancellation()
                let staged = path(entry, under: stagingPath)
                if entry.directory {
                    _ = try await shell("mkdir -m 700 -- \(RemoteLocation.shellQuote(staged))")
                } else {
                    // Fail before any replacement if distinct local names map
                    // to one remote entry (case/normalization equivalence).
                    _ = try await shell("umask 077; set -C; : > \(RemoteLocation.shellQuote(staged))")
                    try await transfer(entry.source, staged)
                }
            }
            try Task.checkCancellation()
            switch await publish(preparationRequests(entries, mask: mask)) {
            case .committed: break
            case .notSent(let detail), .rejected(_, let detail), .uncertain(let detail):
                try Task.checkCancellation()
                throw RemoteOperationError(message: String(localized: "Remote file replacement was refused: \(detail)"))
            }
            try Task.checkCancellation()
            // Protocol probes and potentially many per-file permission round
            // trips must finish before this final best-effort conflict check.
            _ = try await shell(validationScript)
            try Task.checkCancellation()
        } catch {
            do { try await cleanup(shell) } catch { throw recoveryError(error.localizedDescription) }
            throw error
        }

        let outcome = await publish(publicationRequests(entries))
        switch outcome {
        case .committed:
            do { try await cleanup(shell) } catch {
                let recovery = recoveryDirectory, detail = error.localizedDescription
                return [String(localized: "Folder saved, but recovery data remains at \(recovery): \(detail)")]
            }
            return []
        case .notSent(let detail):
            do { try await cleanup(shell) } catch { throw recoveryError(error.localizedDescription) }
            try Task.checkCancellation()
            throw RemoteOperationError(message: String(localized: "Remote file replacement was refused: \(detail)"))
        case .rejected(_, let detail), .uncertain(let detail):
            let recovery = recoveryError(detail)
            if Task.isCancelled { throw RemoteUploadInterruption(details: [recovery.message]) }
            throw recovery
        }
    }

    private func recoveryError(_ detail: String) -> RemoteUploadRecoveryError {
        let target = destination, original = recoveryDirectory + "/original", staged = stagingPath
        return RemoteUploadRecoveryError(message: String(localized:
            "Folder replacement incomplete: \(target). Do not retry automatically. Original: \(original); staged: \(staged). \(detail)"))
    }

    private func cleanup(_ shell: @escaping Shell) async throws {
        // Runs in a detached task, so it still runs after the task was cancelled.
        // All staging directories stay 0700, so no chmod is needed before `rm -rf`.
        // Never chmod hard-linked files: they may already be the published destination's inodes.
        let command = "rm -rf -- \(RemoteLocation.shellQuote(recoveryDirectory))"
        _ = try await Task.detached { try await shell(command) }.value
    }

    /// Builds the upload plan for a local folder.
    ///
    /// Symlinks are followed; each item is recorded with the mode of its resolved target.
    ///
    /// - Parameter root: The local folder to upload.
    /// - Returns: All entries depth-first, root first, children sorted by name.
    /// - Throws: `CocoaError(.fileReadUnsupportedScheme)` if `root` is not a folder.
    ///   ``RemoteOperationError`` on a folder symlink cycle or an entry that is neither a folder
    ///   nor a regular file. `CancellationError` if the task is cancelled. File-system errors
    ///   from reading attributes or folder contents are rethrown.
    static func plan(_ root: URL) throws -> [Entry] {
        var entries: [Entry] = []
        try append(root, relative: "", ancestors: [], into: &entries)
        guard entries.first?.directory == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        return entries
    }

    private static func append(_ source: URL, relative: String, ancestors: Set<URL>, into entries: inout [Entry]) throws {
        try Task.checkCancellation()
        let canonical = source.resolvingSymlinksInPath().standardizedFileURL
        guard !ancestors.contains(canonical) else {
            throw RemoteOperationError(message: String(localized: "Upload stopped at a folder symlink cycle: \(source.path)"))
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: canonical.path)
        let kind = attributes[.type] as? FileAttributeType
        guard kind == .typeDirectory || kind == .typeRegular,
              let permissions = attributes[.posixPermissions] as? NSNumber else {
            throw RemoteOperationError(message: String(localized: "Unsupported upload entry: \(source.path)"))
        }
        let directory = kind == .typeDirectory
        entries.append(Entry(source: source, relativePath: relative, directory: directory,
                             mode: permissions.uint32Value & (directory ? 0o1777 : 0o777)))
        if directory {
            for child in try FileManager.default.contentsOfDirectory(at: canonical, includingPropertiesForKeys: nil)
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let path = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
                try append(child, relative: path, ancestors: ancestors.union([canonical]), into: &entries)
            }
        }
    }

    private func path(_ entry: Entry, under root: String) -> String {
        entry.relativePath.isEmpty ? root : root + "/" + entry.relativePath
    }

    private func preparationRequests(_ entries: [Entry], mask: UInt32) -> [SFTPRename.Request] {
        let probe = recoveryDirectory + "/probe"
        // Exercise every protocol operation before retiring the original. A
        // server may advertise hardlink while denying standard write requests.
        var result: [SFTPRename.Request] = [.mkdir(probe, 0o700), .permissions(probe, 0o700)]
        if entries.contains(where: { !$0.directory }) {
            result += [.hardlink(recoveryDirectory + "/probe-source", probe + "/link"), .remove(probe + "/link")]
        }
        result.append(.remove(recoveryDirectory + "/probe-source"))
        for entry in entries where !entry.directory {
            result.append(.permissions(path(entry, under: stagingPath), entry.mode & ~mask))
        }
        return result
    }

    private func publicationRequests(_ entries: [Entry]) -> [SFTPRename.Request] {
        var result: [SFTPRename.Request] = [.remove(destination), .mkdir(destination, 0o700)]
        for entry in entries.dropFirst() {
            let target = path(entry, under: destination)
            result.append(entry.directory ? .mkdir(target, 0o700) : .hardlink(path(entry, under: stagingPath), target))
        }
        // Children first, outer directory last: read-only/private source modes
        // must not prevent publication of their own descendants.
        for entry in entries.reversed() where entry.directory {
            result.append(.permissions(path(entry, under: destination), entry.mode))
        }
        return result
    }

    /// Shell definitions shared by both scripts: quoted paths and GNU or BSD variants of the helpers.
    ///
    /// The GNU forms are used when `stat -c` works on the parent folder.
    /// `snapshot` prints device, inode, owner, group, mode, size and times; `clone` copies with metadata.
    /// `protect` makes the recovery folder private; on BSD, `chmod -N` first removes ACL entries it may have inherited.
    private var prelude: String {
        """
        set -eu
        LC_ALL=C; export LC_ALL
        dst=\(RemoteLocation.shellQuote(destination))
        recovery=\(RemoteLocation.shellQuote(recoveryDirectory))
        if stat -c '%d' -- \(RemoteLocation.shellQuote(RemoteFileService.parentPath(destination))) >/dev/null 2>&1; then
          snapshot() { stat -c '%d:%i:%u:%g:%a:%s:%.9Y:%.9Z' -- "$1"; }
          clone() { cp -R -P --preserve=mode,ownership,timestamps,xattr -- "$1" "$2"; }
          protect() { chmod -- 700 "$1"; }
        else
          snapshot() { stat -f '%d:%i:%u:%g:%Lp:%z:%.9Fm:%.9Fc' "$1"; }
          clone() { cp -RpP "$1" "$2"; }
          protect() { chmod -N "$1"; chmod -- 700 "$1"; }
        fi
        regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
        owners() { snapshot "$1" | awk -F: '{print $3 ":" $4}'; }
        """
    }

    /// The shell script that snapshots and clones the original entry and creates the recovery folder.
    ///
    /// It fails if `destination` is a folder or neither a regular file nor a symlink.
    /// On success it prints `ready:` followed by the remote umask in octal.
    /// On failure its exit trap removes the recovery folder.
    private var prepareScript: String {
        prelude + "\n" + """
        mask=$(umask)
        umask 077
        mkdir -m 700 -- "$recovery"
        ready=no
        trap 'if [ "$ready" != yes ]; then rm -rf -- "$recovery"; fi' 0
        protect "$recovery"
        [ ! -d "$dst" ]
        if [ -L "$dst" ]; then kind=link; else regular "$dst"; kind=file; fi
        snapshot "$dst" > "$recovery/before"
        clone "$dst" "$recovery/original"
        if [ "$kind" = file ]; then
          regular "$recovery/original"
        else
          [ -L "$recovery/original" ]
        fi
        [ "$(owners "$dst")" = "$(owners "$recovery/original")" ]
        mkdir -m 700 -- "$recovery/tree"
        : > "$recovery/probe-source"
        ready=yes
        printf 'ready:%s' "$mask"
        """
    }

    /// The shell script that checks, right before publication, that `destination` still matches the snapshot.
    private var validationScript: String {
        prelude + "\n" + """
        [ ! -d "$dst" ]
        [ -L "$dst" ] || regular "$dst"
        [ "$(snapshot "$dst")" = "$(cat "$recovery/before")" ]
        """
    }
}
