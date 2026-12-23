import Foundation
import AppKit

/// Error in remote (SSH) operations, with a user-friendly message.
struct RemoteOperationError: LocalizedError {
    let message: String
    /// The server may have applied the operation before its reply was lost.
    var requiresVerification = false
    var errorDescription: String? { message }
}

/// SFTP cannot tell us whether two spellings name distinct entries in this
/// directory. Treat ambiguous groups like a local volume with unknown rules.
struct RemoteUploadNames {
    let reserved: Set<String>
    let blocked: Set<String>
    let failures: [String]

    init(_ names: [String]) {
        reserved = Set(names.map(VolumeNameRules.folded))
        let groups = VolumeNameRules.collisions(names, caseSensitive: nil)
            .sorted { $0.lexicographicallyPrecedes($1) }
        blocked = Set(groups.joined())
        failures = groups.map(VolumeNameRules.collisionMessage)
    }
}

/// Accesses remote folders via system OpenSSH (`/usr/bin/ssh`, `/usr/bin/scp`).
///
/// The service uses the user's `~/.ssh/config` (aliases, keys, jump hosts).
/// It has no authentication UI of its own and stores no credentials.
/// Exact-path mutations use the SFTP subsystem (`ssh -s sftp`, see `SFTPRename`).
/// Connections are multiplexed via ControlMaster: the first command authenticates,
/// later commands reuse its socket.
final class RemoteFileService: @unchecked Sendable {
    /// Runs an executable with arguments and returns its exit status and output (test injection).
    typealias CommandRunner = @Sendable (String, [String]) async throws -> (status: Int32, stdout: Data, stderr: Data)
    /// Publishes a staged upload with one SFTP request (rename or no-clobber hard link):
    /// host, source, destination, replacing (test injection).
    typealias RenameRunner = @Sendable (RemoteEndpoint, String, String, Bool) async -> SFTPRename.Outcome
    /// Sends a batch of SFTP requests to a host (test injection).
    typealias PublicationRunner = @Sendable (RemoteEndpoint, [SFTPRename.Request]) async -> SFTPRename.Outcome
    /// The shared instance using the real ssh/scp transports.
    static let shared = RemoteFileService()

    private let sshPath = "/usr/bin/ssh"
    private let scpPath = "/usr/bin/scp"
    private let controlDir: URL
    private let commandRunner: CommandRunner?
    private let renameRunner: RenameRunner?
    private let publicationRunner: PublicationRunner?

    /// Creates a service; the optional runners replace the real transports in tests.
    ///
    /// With an injected `commandRunner`, no ControlMaster directory is prepared.
    /// SFTP requests without their own injected runner are then reported as not sent.
    ///
    /// - Parameters:
    ///   - commandRunner: Replaces launching `ssh`/`scp`; `nil` runs the real processes.
    ///   - renameRunner: Replaces the SFTP request that publishes staged uploads.
    ///   - publicationRunner: Replaces SFTP request batches (folder publication, no-clobber moves).
    init(commandRunner: CommandRunner? = nil, renameRunner: RenameRunner? = nil, publicationRunner: PublicationRunner? = nil) {
        self.commandRunner = commandRunner
        self.renameRunner = renameRunner
        self.publicationRunner = publicationRunner
        // Short path under /tmp: a ControlMaster socket path must fit the
        // 104-character Unix socket limit, and Application Support plus the
        // hash would be too long. Mode 0700 and the uid suffix: only the owning
        // user may access the socket directory (otherwise ssh refuses to use it).
        controlDir = URL(fileURLWithPath: "/tmp/sudocmd-ssh-\(getuid())", isDirectory: true)
        if commandRunner == nil { _ = Self.prepareControlDirectory(at: controlDir) }
    }

    /// Makes sure the ControlMaster socket directory exists, belongs to the current user and has mode 0700.
    ///
    /// It runs before every ssh/scp command, not only at init.
    /// /tmp is wiped on reboot and by the periodic tmp cleaner, so the directory can vanish under a long-running app.
    /// Without the re-check, ssh fails with `unix_listener: cannot bind to path … No such file or directory`.
    ///
    /// /tmp is world-writable with a sticky bit.
    /// A path that already exists as a symlink or belongs to another user is therefore never written through.
    /// Callers then connect without multiplexing instead of failing.
    ///
    /// - Parameter url: The socket directory to verify or create.
    /// - Returns: `true` if a safe directory is in place, `false` if none can be established.
    static func prepareControlDirectory(at url: URL) -> Bool {
        let fm = FileManager.default
        // `attributesOfItem` does not follow symlinks: a planted link reports
        // `.typeSymbolicLink` here and is rejected below.
        if let attrs = try? fm.attributesOfItem(atPath: url.path) {
            guard (attrs[.type] as? FileAttributeType) == .typeDirectory,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                return false
            }
            let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
            guard perms == 0o700 else {
                // Loosened permissions (umask, manual chmod): tighten them, since
                // ssh refuses group/other-accessible ControlPath directories.
                return (try? fm.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: url.path)) != nil
            }
            return true
        }
        do {
            // withIntermediateDirectories: false. If a directory appeared between
            // the check and the create (TOCTOU), creating must fail. Otherwise it
            // would silently succeed on an attacker-planted directory in
            // world-writable /tmp. The parent (/tmp) exists.
            try fm.createDirectory(at: url, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        // Re-verify after creating: the `attributes` parameter is subject to
        // umask quirks. A wrong type or owner makes the caller connect without
        // multiplexing; a wrong mode is tightened.
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            return false
        }
        if (attrs[.posixPermissions] as? NSNumber)?.uint16Value != 0o700 {
            return (try? fm.setAttributes([.posixPermissions: 0o700],
                                          ofItemAtPath: url.path)) != nil
        }
        return true
    }

    /// Rejects a host that is not safe to pass to ssh or scp.
    ///
    /// The check is `RemoteEndpoint.isValid`: no empty value, no leading `-`, no whitespace,
    /// control character or URL delimiter, no `:` in the user, and a port in 1–65535.
    /// A leading `-` would be read as an option; `-oProxyCommand=…` would run code.
    /// The check is defense in depth on top of the `--` separator.
    ///
    /// - Throws: ``RemoteOperationError`` if `host` is invalid.
    private func validateHost(_ host: RemoteEndpoint) throws {
        guard host.isValid else {
            throw RemoteOperationError(message: String(localized: "Invalid hostname: “\(host.description)”"))
        }
    }

    /// Returns the options shared by ssh and scp: BatchMode, connect timeout and ControlMaster multiplexing.
    ///
    /// BatchMode disables password prompts, so a missing key fails at once instead of hanging.
    private func commonOptions() -> [String] {
        var options = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8"
        ]
        // Multiplex only when a safe socket directory is available. Otherwise
        // connect plainly (slower: one authentication per command) instead of failing.
        if commandRunner == nil, Self.prepareControlDirectory(at: controlDir) {
            options += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlDir.path)/%C",
                "-o", "ControlPersist=120"
            ]
        }
        return options
    }

    // MARK: - Process helpers

    /// Runs an executable and returns its exit status and complete output.
    ///
    /// stdout and stderr are read concurrently. Reading them one after the other can deadlock:
    /// a child that fills the stderr pipe blocks, while the app still waits for stdout to end.
    /// With an injected `commandRunner`, that runner is called instead.
    ///
    /// - Parameters:
    ///   - launchPath: The path to the local executable.
    ///   - args: Its individual command-line arguments.
    ///   - mutationPaths: Paths to check if a started change loses its acknowledgement. Effect-only
    ///     commands discard stdout. Reads and transactions managing their own recovery leave this empty.
    /// - Returns: The exit status and the output; a non-zero status is normally returned, not thrown.
    /// - Throws: ``RemoteOperationError`` if the process cannot be started or its stdout cannot be read;
    ///   `CancellationError` on a cancelled read or before launch; ``UnconfirmedRemoteChange``
    ///   if a dispatched mutation loses its transport acknowledgement or is interrupted without a confirmed zero exit.
    func run(_ launchPath: String, _ args: [String], mutationPaths: [String] = []) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        try Task.checkCancellation()
        if let commandRunner {
            let result: (status: Int32, stdout: Data, stderr: Data)
            do { result = try await commandRunner(launchPath, args) } catch is CancellationError {
                guard !mutationPaths.isEmpty else { throw CancellationError() }
                throw UnconfirmedRemoteChange(paths: mutationPaths)
            }
            try UnconfirmedRemoteChange.checkExit(paths: mutationPaths, cancelled: Task.isCancelled, status: result.status)
            return (result.status, mutationPaths.isEmpty ? result.stdout : Data(), result.stderr)
        }
        let gate = RemoteProcessGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int32, Data, Data), Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: launchPath)
                    process.arguments = args
                    let outPipe = mutationPaths.isEmpty ? Pipe() : nil
                    let errPipe = Pipe()
                    if let outPipe { process.standardOutput = outPipe } else { process.standardOutput = FileHandle.nullDevice }
                    process.standardError = errPipe
                    process.standardInput = FileHandle.nullDevice  // ssh never waits for input
                    do {
                        try gate.launch(process, interruptOnCancel: true)
                    } catch is CancellationError {
                        cont.resume(throwing: CancellationError())
                        return
                    } catch {
                        cont.resume(throwing: RemoteOperationError(
                            message: String(localized: "Could not start \(launchPath): \(error.localizedDescription)")))
                        return
                    }
                    // Throwing reads (readPipeToEnd). stderr only feeds error texts and
                    // falls back to empty. A failed stdout read is reported below.
                    var output: Result<Data, Error> = .success(Data()); var errData = Data()
                    let group = DispatchGroup()
                    let q = DispatchQueue.global(qos: .userInitiated)
                    if let outPipe {
                        group.enter(); q.async { output = Result { try outPipe.fileHandleForReading.readPipeToEnd() }; group.leave() }
                    }
                    group.enter(); q.async { errData = (try? errPipe.fileHandleForReading.readPipeToEnd()) ?? Data(); group.leave() }
                    group.wait()
                    process.waitUntilExit()
                    do {
                        try UnconfirmedRemoteChange.checkExit(paths: mutationPaths, cancelled: gate.isCancelled,
                            status: process.terminationStatus, normalExit: process.terminationReason == .exit)
                    } catch {
                        cont.resume(throwing: error)
                        return
                    }
                    switch output {
                    case .success(let outData):
                        cont.resume(returning: (process.terminationStatus, outData, errData))
                    case .failure(let error):
                        // Do not treat this as an empty listing or file: the output is unknown.
                        cont.resume(throwing: RemoteOperationError(message:
                            String(localized: "Could not read the output of \(launchPath): \(error.localizedDescription)")))
                    }
                }
            }
        } onCancel: {
            // Esc or a new operation cancels the task: terminate the running
            // ssh/scp, so no orphan process remains.
            gate.cancel()
        }
    }

    /// Translates common ssh errors into clear, localized hints.
    private func friendlyError(host: RemoteEndpoint, stderr: Data) -> RemoteOperationError {
        let label = host.description
        let text = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        // SSH authentication fails with "Permission denied (publickey…)".
        // The parenthesis or "publickey" tells it apart from a file-permission
        // error: scp onto a write-protected remote file reports a bare
        // "Permission denied" without parentheses.
        if lower.contains("publickey") || lower.contains("permission denied (") {
            return RemoteOperationError(message:
                // swiftlint:disable:next line_length
                String(localized: "Authentication with “\(host.description)” failed. Please add a key to the ssh-agent (`ssh-add`) — for security reasons SudoCommander does not prompt for passwords."))
        }
        if lower.contains("permission denied") {
            return RemoteOperationError(message:
                String(localized: "No permission on “\(label)”: write access denied (Permission denied). Check file/folder permissions."))
        }
        if lower.contains("could not resolve") || lower.contains("name or service not known") {
            return RemoteOperationError(message: String(localized: "Host “\(host.description)” not found (check DNS/alias)."))
        }
        if lower.contains("host key verification failed") || lower.contains("known_hosts") {
            let command = host.quotedSSHArguments
            return RemoteOperationError(message:
                String(localized: "Host key of “\(label)” is unknown. Please connect once in the terminal (`ssh \(command)`) and confirm the fingerprint."))
        }
        if lower.contains("connection timed out") || lower.contains("operation timed out") {
            return RemoteOperationError(message: String(localized: "Connection to “\(host.description)” timed out."))
        }
        let detail = text.isEmpty ? String(localized: "Unknown error.") : text
        return RemoteOperationError(message: String(localized: "SSH error with “\(host.description)”: \(detail)"))
    }

    // MARK: - Resolve home

    /// Returns the home directory (e.g. "/home/user") via `pwd`.
    ///
    /// - Returns: The trimmed output of `pwd`, or `/` if it is empty.
    /// - Throws: ``RemoteOperationError`` if the host is invalid, ssh cannot be started, or the
    ///   remote command fails (message derived from ssh's error output); `CancellationError` if the task is cancelled.
    func resolveHome(host: RemoteEndpoint) async throws -> String {
        try validateHost(host)
        let (status, out, err) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, "pwd"])
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
        let home = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return home.isEmpty ? "/" : home
    }

    // MARK: - Listing

    /// Reads the metadata of one exact remote entry for the conflict dialog.
    ///
    /// It reads the server's entry, never a local path of the same name.
    /// Exit status 44 of the remote script means absent; other failures are errors.
    ///
    /// - Parameters:
    ///   - host: The server.
    ///   - path: The absolute remote path.
    /// - Returns: The metadata, or `nil` if the entry does not exist.
    /// - Throws: ``RemoteOperationError`` if the host is invalid, `path` is not absolute or contains NUL,
    ///   ssh cannot be started, the remote command fails, or its output cannot be parsed;
    ///   `CancellationError` if the task is cancelled.
    func entryMetadata(host: RemoteEndpoint, path: String) async throws -> ConflictItemMetadata? {
        try validateHost(host)
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw RemoteOperationError(message: String(localized: "Invalid remote entry metadata: \(path)"))
        }
        let args = commonOptions() + host.portOptions + ["--", host.sshTarget, ConflictItemMetadata.remoteCommand(path: path)]
        let (status, output, error) = try await run(sshPath, args)
        if status == 44 { return nil }
        guard status == 0 else { throw friendlyError(host: host, stderr: error) }
        return try ConflictItemMetadata.parseRemote(output, path: path)
    }

    /// Lists the remote folder `path` on `host`.
    ///
    /// Uses GNU `find -printf` on the server. Symlinks to folders are marked as enterable.
    ///
    /// - Parameters:
    ///   - host: The server.
    ///   - path: The absolute remote folder; an empty string means `/`.
    ///   - showHidden: Whether to include names starting with `.`.
    /// - Returns: Sorted FileItems with `sftp://` URLs, preceded by a ".." entry unless `path` is the root.
    /// - Throws: ``RemoteOperationError`` if the host is invalid, ssh cannot be started, the remote
    ///   command fails (message derived from ssh's error output), or the listing contains invalid or
    ///   unsupported filenames; `CancellationError` if the task is cancelled.
    func listDirectory(host: RemoteEndpoint, path: String, showHidden: Bool) async throws -> [FileItem] {
        try validateHost(host)
        let dirPath = path.isEmpty ? "/" : path
        // The remote shell expands the find path, so it is single-quoted
        // (no injection, no word splitting). scp needs no quoting (see `download`).
        // %Y is the type of a symlink's target, so directory symlinks become
        // enterable. Like %y and -printf it is GNU-only.
        // -H (POSIX) follows the start path if it is a symlink. Without it,
        // entering a directory symlink lists nothing: find treats the link
        // itself as the only entry, which -mindepth 1 excludes.
        let remoteCmd =
            "find -H \(RemoteLocation.shellQuote(dirPath)) -maxdepth 1 -mindepth 1 "
            + "-printf '%y\\t%Y\\t%s\\t%T@\\t%f\\0'"
        let (status, out, err) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, remoteCmd])
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
        return try Self.parseDirectoryListing(out, host: host, path: dirPath, showHidden: showHidden)
    }

    /// Parses the NUL-separated `find -printf` output of `listDirectory` into file items.
    ///
    /// A pure function, so tests can parse fixtures without a server.
    ///
    /// - Parameters:
    ///   - out: The raw output: records of type, target type, size, mtime and name, each NUL-terminated.
    ///   - host: The server, used to build the item URLs.
    ///   - path: The listed folder; an empty string means `/`.
    ///   - showHidden: Whether to include names starting with `.`.
    /// - Returns: The items sorted for display, preceded by a ".." entry unless `path` is the root.
    /// - Throws: ``RemoteOperationError`` if the output is not NUL-terminated, a record is not valid
    ///   UTF-8 or has the wrong number of fields, or a name contains `/`.
    static func parseDirectoryListing(_ out: Data, host: RemoteEndpoint, path: String, showHidden: Bool) throws -> [FileItem] {
        let dirPath = path.isEmpty ? "/" : path
        let invalidListing = RemoteOperationError(message: String(localized:
            "Remote folder listing contains invalid or unsupported filenames."))
        guard out.isEmpty || out.last == 0 else { throw invalidListing }
        var items: [FileItem] = []
        if dirPath != "/" {
            let parent = Self.parentPath(dirPath)
            if let parentURL = RemoteLocation.url(host: host, path: parent) {
                items.append(FileItem(
                    id: parentURL.absoluteString, url: parentURL, name: "..", displayName: "..",
                    kind: .parent, size: nil, modificationDate: nil, typeDescription: "",
                    isHidden: false, isDirectoryLike: true))
            }
        }

        for record in out.split(separator: 0, omittingEmptySubsequences: true) {
            // Lossy decoding could map a non-UTF-8 name onto a real name that
            // contains U+FFFD. Its row would then copy or delete the wrong remote file.
            guard let line = String(bytes: record, encoding: .utf8) else { throw invalidListing }
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5 else { throw invalidListing }
            let typeChar = parts[0]
            let targetType = parts[1]
            let size = Int64(parts[2])
            let mtime = Double(parts[3])
            let name = String(parts[4])
            guard !name.contains("/") else { throw invalidListing }
            if name.isEmpty || name == "." || name == ".." { continue }
            let isHidden = name.hasPrefix(".")
            if isHidden && !showHidden { continue }

            let (kind, isDirLike) = listingKind(typeChar, targetType: targetType)
            guard let itemURL = RemoteLocation.url(
                host: host, path: (dirPath == "/" ? "" : dirPath) + "/" + name) else { continue }

            let ext = (name as NSString).pathExtension
            let typeDesc: String
            switch kind {
            case .directory: typeDesc = String(localized: "Folder")
            case .symbolicLink: typeDesc = String(localized: "Alias")
            default: typeDesc = FileItem.standardTypeDescription(forExtension: ext, isDirectoryLike: false)
            }

            items.append(FileItem(
                id: itemURL.absoluteString, url: itemURL, name: name, displayName: name,
                kind: kind, size: isDirLike ? nil : size,
                modificationDate: mtime.map { Date(timeIntervalSince1970: $0) } ?? nil,
                typeDescription: typeDesc, isHidden: isHidden, isDirectoryLike: isDirLike))
        }
        return items.sortedForCommander()
    }

    private static func listingKind(_ type: Substring, targetType: Substring) -> (FileItem.Kind, Bool) {
        switch type {
        case "d": return (.directory, true)
        case "f": return (.regularFile, false)
        case "l": return (.symbolicLink, targetType == "d")
        default: return (.other, false)
        }
    }

    // MARK: - Transfer (download, upload)

    /// Downloads remote items into a local staging folder.
    ///
    /// Runs one `scp` per top-level entry (recursively for ordinary transfers only). Each entry lands in its own subfolder of the
    /// staging folder, so case-only name twins cannot collide. A failed item's partial output
    /// is removed. As in the local `FileOperationService`, failures are collected per item;
    /// only cancellation aborts the batch.
    ///
    /// - Parameters:
    ///   - items: The remote items; all must be on the same server. The ".." entry is ignored.
    ///   - localDir: The local staging folder; one numbered subfolder is created per item.
    ///   - recursive: Whether folders may be downloaded. Preview requests permit only a file.
    ///   - progress: Called on the main actor before each item.
    /// - Returns: The local copies of all completely transferred items plus per-item failure messages;
    ///   an empty result if there is nothing to download or the first item has no valid endpoint.
    /// - Throws: ``RemoteOperationError`` if the host is invalid or the items belong to different servers;
    ///   `CancellationError` if the task is cancelled.
    @discardableResult
    func download(items: [FileItem], toLocalDirectory localDir: URL, recursive: Bool = true,
                  progress: FileOperationService.ProgressCallback?) async throws -> RemoteDownloadResult {
        let actionable = items.filter { !$0.isParentEntry }
        guard let first = actionable.first, let host = RemoteLocation.endpoint(for: first.url) else { return RemoteDownloadResult() }
        try validateHost(host)
        guard actionable.allSatisfy({ RemoteLocation.endpoint(for: $0.url) == host }) else {
            throw RemoteOperationError(message: String(localized:
                "Download selection contains items from different servers."))
        }
        let total = actionable.count
        var result = RemoteDownloadResult()
        for (index, item) in actionable.enumerated() {
            try Task.checkCancellation()
            if let progress {
                let snap = OperationProgress(currentItem: index + 1, totalItems: total,
                                             itemName: item.name, bytesDone: 0, bytesTotal: nil)
                await MainActor.run { progress(snap) }
            }
            // scp uses the SFTP protocol on macOS and runs no remote shell, so
            // the path is not shell-quoted: quotes would become part of the name.
            // `--` keeps a path from being read as an option.
            let remotePath = RemoteLocation.remotePath(for: item.url)
            // scp glob-expands a download source, so it is escaped
            // (see `scpGlobEscape`). Upload targets stay unescaped.
            let source = "\(host.scpTarget):\(RemoteLocation.scpGlobEscape(remotePath))"
            let slot = localDir.appendingPathComponent(String(index), isDirectory: true)
            // -p keeps the server's modification times and permission bits.
            // The local merge after the download compares the times and asks
            // before it replaces a newer file.
            let args = commonOptions() + host.portOptions + (recursive ? ["-r"] : []) + ["-p", "--", source, slot.path]
            do {
                try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
                let (status, _, err) = try await run(scpPath, args)
                guard status == 0 else { throw friendlyError(host: host, stderr: err) }
                let local = slot.appendingPathComponent(item.name)
                guard (try? local.checkResourceIsReachable()) == true,
                      recursive || (try? FileManager.default.attributesOfItem(atPath: local.path)[.type] as? FileAttributeType) == .typeRegular else {
                    throw RemoteOperationError(message: String(localized: "Download did not produce the expected item"))
                }
                result.downloaded.append(local)
            } catch is CancellationError {
                POSIXFileSystem.makeRemovable(slot)
                try? FileManager.default.removeItem(at: slot)
                throw CancellationError()
            } catch {
                POSIXFileSystem.makeRemovable(slot)
                try? FileManager.default.removeItem(at: slot)
                result.failures.append("\(item.name): \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Returns the resolved byte size of a remote path (following symlinks), or `nil` if unavailable.
    func remoteTargetSize(host: RemoteEndpoint, path: String) async throws -> Int64? {
        try validateHost(host)
        let quoted = RemoteLocation.shellQuote(path)
        let cmd = "stat -L -c '%s' -- \(quoted) 2>/dev/null || stat -L -f '%z' -- \(quoted) 2>/dev/null"
        let (status, out, _) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, cmd])
        guard status == 0, let text = String(bytes: out, encoding: .utf8) else { return nil }
        return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Uploads local items into a remote folder.
    ///
    /// Each item goes through `uploadFile(localURL:toHost:remotePath:newerFiles:requireNew:)`, so the
    /// exact-target and folder-merge rules apply. Per-item failures do not stop the batch.
    ///
    /// - Parameters:
    ///   - items: The local items; the ".." entry is ignored.
    ///   - host: The server.
    ///   - remoteDirectory: The remote folder that receives the items.
    ///   - progress: Called on the main actor before each item.
    /// - Returns: The number of uploaded items and the non-fatal warnings.
    /// - Throws: ``RemoteOperationError`` if the host is invalid. `CancellationError` or
    ///   ``RemoteUploadInterruption`` (when warnings or recovery paths were collected) if the task is
    ///   cancelled. ``FileOperationBatchError`` if at least one item failed.
    @discardableResult
    func upload(items: [FileItem], toHost host: RemoteEndpoint, remoteDirectory: String,
                progress: FileOperationService.ProgressCallback?) async throws -> (count: Int, warnings: [String]) {
        try validateHost(host)
        let actionable = items.filter { !$0.isParentEntry }
        let total = actionable.count
        let names = RemoteUploadNames(actionable.map(\.name))
        var failures = names.failures
        var succeeded = 0
        var warnings: [String] = []
        var recoveryDetails: [String] = []
        for (index, item) in actionable.enumerated() {
            try RemoteUploadInterruption.check(warnings: warnings, recovery: recoveryDetails)
            if names.blocked.contains(item.name) { continue }
            if let progress {
                let snap = OperationProgress(currentItem: index + 1, totalItems: total,
                                             itemName: item.name, bytesDone: 0, bytesTotal: nil)
                await MainActor.run { progress(snap) }
            }
            do {
                let path = (remoteDirectory as NSString).appendingPathComponent(item.name)
                warnings += try await uploadFile(localURL: item.url, toHost: host, remotePath: path)
                succeeded += 1
            } catch let interrupted as RemoteUploadInterruption {
                throw RemoteUploadInterruption.cancellation(warnings: warnings, recovery: recoveryDetails, previous: interrupted.details)
            } catch is CancellationError {
                throw RemoteUploadInterruption.cancellation(warnings: warnings, recovery: recoveryDetails)
            } catch {
                failures.append(FileOperationBatchError.uploadFailure(item.name, error: error))
                recoveryDetails += FileOperationBatchError.recoveryDetails(for: error)
            }
        }
        if !failures.isEmpty {
            throw FileOperationBatchError(action: String(localized: "Upload"),
                                          succeededCount: succeeded, failures: failures, warnings: warnings,
                                          recoveryDetails: recoveryDetails)
        }
        return (succeeded, warnings)
    }

    /// Uploads one local item to an exact remote path.
    ///
    /// An existing real folder is merged recursively.
    /// It is never replaced and never used as an implicit container for a single file.
    /// Regular files are staged and published atomically; scp never opens the final destination for writing.
    ///
    /// - Parameters:
    ///   - localURL: The local file or folder.
    ///   - host: The server.
    ///   - remotePath: The exact absolute remote target path.
    ///   - newerFiles: Asks before a merge replaces a remote file that is newer than
    ///     the local one (Overwrite, Skip, Rename); `nil` replaces without asking.
    ///     The item at `remotePath` itself is not asked about: the caller's conflict
    ///     dialog covered it.
    ///   - requireNew: Reject an entry that appeared after a free name was chosen.
    ///     This also prevents an implicit merge into a newly occupied folder.
    /// - Returns: Non-fatal warnings, e.g. recovery data that could not be removed.
    /// - Throws: ``RemoteOperationError`` if the host or path is invalid, a folder would be replaced by a
    ///   file, the target is a folder symlink, a local symlink cycle is found, the server refuses the
    ///   replacement, or an ssh/scp command fails. `CocoaError` if `localURL` is not a file URL or does not
    ///   exist. ``FileOperationBatchError`` if items inside a merged folder failed.
    ///   ``RemoteUploadRecoveryError`` if a replacement did not complete safely and recovery data remains.
    ///   `CancellationError` or ``RemoteUploadInterruption`` if the task is cancelled, also when the user
    ///   cancels in the `newerFiles` dialog. Local file-system errors are rethrown.
    @discardableResult
    func uploadFile(localURL: URL, toHost host: RemoteEndpoint, remotePath: String,
                    newerFiles: FileOperationService.NewerFileGate? = nil, requireNew: Bool = false) async throws -> [String] {
        try await uploadItem(localURL: localURL, host: host, remotePath: remotePath, ancestors: [],
                             newerFiles: newerFiles, policy: requireNew ? .createOnly : .replace) ?? []
    }

    private enum UploadPolicy {
        case createOnly, replace
        case mergeChild(reserving: Set<String>)
    }

    /// A skipped merge child returns nil. A completed upload can have zero warnings.
    private func uploadItem(localURL: URL, host: RemoteEndpoint, remotePath: String, ancestors: Set<URL>,
                            newerFiles: FileOperationService.NewerFileGate?, policy: UploadPolicy) async throws -> [String]? {
        try Task.checkCancellation()
        try validateHost(host)
        try ensureSafe(remotePath, action: String(localized: "Upload"))
        guard localURL.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let (kind, remoteModified) = try await uploadTarget(host: host, path: remotePath)
        try Task.checkCancellation()
        if case .createOnly = policy, kind != .missing {
            throw RemoteOperationError(message: String(localized: "Destination already exists: \(remotePath)"))
        }
        if kind == .directory || kind == .linkedDirectory {
            guard isDir.boolValue else {
                throw RemoteOperationError(message:
                    String(localized: "An existing folder is not replaced by a file (folder protection)"))
            }
            guard kind != .linkedDirectory else {
                throw RemoteOperationError(message:
                    String(localized: "Upload cannot merge through a destination folder symlink: \(remotePath)"))
            }
        }
        if isDir.boolValue {
            if kind == .other {
                return try await replaceRemoteEntryWithDirectory(localURL: localURL, host: host, path: remotePath)
            }
            // Read this level before reserving a new name. A later child failure still
            // leaves the private partial folder and any completed siblings intact.
            let listing = try UploadDirectory(localURL, ancestors: ancestors)
            if kind == .directory {
                return try await uploadChildren(listing, host: host, path: remotePath, newerFiles: newerFiles, merging: true)
            }
            return try await uploadNewDirectory(listing, host: host, path: remotePath)
        }
        if case .mergeChild(let reserved) = policy, kind == .other, let newerFiles {
            guard let target = try await newerFileTarget(localURL: localURL, host: host, remotePath: remotePath,
                                                         remoteModified: remoteModified, gate: newerFiles,
                                                         reserving: reserved) else { return nil }
            return try await runFileTransaction(localURL: localURL, host: host, path: target,
                                                editor: nil, requireNew: target != remotePath).warnings
        }
        return try await runFileTransaction(localURL: localURL, host: host, path: remotePath,
                                            editor: nil, requireNew: kind == .missing).warnings
    }

    /// Reads the identity of a remote regular file and the link, if any, through which it was selected.
    func editorBinding(at selected: URL) async throws -> RemoteEditorBinding {
        try Task.checkCancellation()
        let path = RemoteLocation.remotePath(for: selected)
        guard let host = RemoteLocation.endpoint(for: selected), Self.isSafeMutationPath(path) else { throw RemoteEditorBinding.changed }
        let args = commonOptions() + host.portOptions + ["--", host.sshTarget, RemoteEditorBinding.probeScript(path: path)]
        let (status, output, error) = try await run(sshPath, args)
        guard status == 0 else { throw friendlyError(host: host, stderr: error) }
        return try RemoteEditorBinding.decode(output, selectedURL: selected)
    }

    /// Publishes only to the bound referent. A confirmed save without a provable
    /// successor binding remains a success but cannot be used for another edit.
    func saveEditedFile(_ localURL: URL, binding: RemoteEditorBinding) async throws -> (next: RemoteEditorBinding?, warnings: [String]) {
        guard let host = RemoteLocation.endpoint(for: binding.selectedURL),
              try await editorBinding(at: binding.selectedURL) == binding else { throw RemoteEditorBinding.changed }
        let receipt = try await runFileTransaction(localURL: localURL, host: host, path: binding.path, editor: binding)
        if let stage = receipt.stage, let after = try? await editorBinding(at: binding.selectedURL),
           binding.sameSelection(as: after), after.target.publishedIdentity == stage.publishedIdentity {
            return (after, receipt.warnings)
        }
        let note = String(localized: "Saved. Reopen the file before editing again: its new server version could not be verified.")
        return (nil, receipt.warnings + [note])
    }

    private func runFileTransaction(localURL: URL, host: RemoteEndpoint, path: String,
                                    editor: RemoteEditorBinding?,
                                    requireNew: Bool = false) async throws -> RemoteFileTransaction.Publication {
        let transaction = RemoteFileTransaction(destination: path, editor: editor)
        return try await transaction.upload(localURL: localURL, requireNew: requireNew, shell: { command in
            let arguments = self.commonOptions() + host.portOptions + ["--", host.sshTarget, command]
            let (status, output, error) = try await self.run(self.sshPath, arguments)
            guard status == 0 else { throw self.friendlyError(host: host, stderr: error) }
            return output
        }, transfer: { staged in
            try await self.transferUpload(localURL: localURL, host: host, path: staged, recursive: false)
        }, rename: { source, destination, replacing in
            if let runner = self.renameRunner { return await runner(host, source, destination, replacing) }
            // An injected test transport must never accidentally contact a host.
            guard self.commandRunner == nil else { return .notSent("No injected SFTP rename transport") }
            let arguments = self.commonOptions() + host.portOptions + ["-T", "-s", "--", host.sshTarget, "sftp"]
            return await SFTPRename.perform(executable: self.sshPath, arguments: arguments,
                                           source: source, destination: destination, replacing: replacing)
        })
    }

    private struct UploadDirectory {
        let source: URL
        let children: [URL]
        let lineage: Set<URL>

        init(_ localURL: URL, ancestors: Set<URL>) throws {
            source = localURL.resolvingSymlinksInPath().standardizedFileURL
            guard !ancestors.contains(source) else {
                throw RemoteOperationError(message: String(localized: "Upload stopped at a folder symlink cycle: \(localURL.path)"))
            }
            children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            lineage = ancestors.union([source])
        }
    }

    private func uploadNewDirectory(_ listing: UploadDirectory, host: RemoteEndpoint, path: String) async throws -> [String] {
        let attributes = try FileManager.default.attributesOfItem(atPath: listing.source.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        // Match OpenSSH's directory mode mask (no setuid/setgid propagation).
        let mode = String(permissions.intValue & 0o1777, radix: 8)
        let quoted = RemoteLocation.shellQuote(path)
        let options = commonOptions() + host.portOptions + ["--", host.sshTarget]
        try Task.checkCancellation()
        // Reserve the exact name with mode 700. A failed or cancelled partial
        // upload stays private. Never delete the folder or completed children.
        let note = String(localized:
            "The new upload folder may still have private permissions (0700). Check its contents and permissions: \(path)")
        do {
            let (created, _, createError) = try await run(sshPath, options + ["mkdir -m 700 -- \(quoted)"], mutationPaths: [path])
            guard created == 0 else { throw friendlyError(host: host, stderr: createError) }
        } catch let uncertain as UnconfirmedRemoteChange {
            throw RemoteUploadRecoveryError(message: uncertain.localizedDescription + "\n" + note)
        }
        var warnings: [String] = []
        do {
            // We created an empty folder. No replacement was authorized inside it.
            warnings = try await uploadChildren(listing, host: host, path: path, newerFiles: nil, merging: false)
            try Task.checkCancellation()
            let finalize = "if [ -d \(quoted) ] && [ ! -L \(quoted) ]; then chmod -- \(mode) \(quoted); else exit 1; fi"
            let (status, _, error) = try await run(sshPath, options + [finalize], mutationPaths: [path])
            guard status == 0 else { throw friendlyError(host: host, stderr: error) }
            return warnings
        } catch {
            if var batch = error as? FileOperationBatchError { batch.warnings.append(note); throw batch }
            if let interruption = error as? RemoteUploadInterruption {
                throw RemoteUploadInterruption(details: interruption.details + [note])
            }
            if error is CancellationError { throw RemoteUploadInterruption(details: warnings + [note]) }
            throw RemoteUploadRecoveryError(message: ([error.localizedDescription] + warnings + [note]).joined(separator: "\n"))
        }
    }

    private func uploadChildren(_ listing: UploadDirectory, host: RemoteEndpoint, path: String,
                                newerFiles: FileOperationService.NewerFileGate?, merging: Bool) async throws -> [String] {
        try Task.checkCancellation()
        // Only a merge may replace an existing entry. In a new folder
        // exclusive creation protects each previously published sibling.
        let names = RemoteUploadNames(merging ? listing.children.map(\.lastPathComponent) : [])
        let policy: UploadPolicy = merging ? .mergeChild(reserving: names.reserved) : .createOnly
        var failures = names.failures
        var succeeded = 0
        var warnings: [String] = []
        var recoveryDetails: [String] = []
        for child in listing.children {
            try RemoteUploadInterruption.check(warnings: warnings, recovery: recoveryDetails)
            if names.blocked.contains(child.lastPathComponent) { continue }
            do {
                guard let notices = try await uploadItem(
                    localURL: child, host: host, remotePath: (path as NSString).appendingPathComponent(child.lastPathComponent),
                    ancestors: listing.lineage, newerFiles: newerFiles, policy: policy) else { continue }
                warnings += notices
                succeeded += 1
            } catch let interrupted as RemoteUploadInterruption {
                throw RemoteUploadInterruption.cancellation(warnings: warnings, recovery: recoveryDetails, previous: interrupted.details)
            } catch is CancellationError {
                throw RemoteUploadInterruption.cancellation(warnings: warnings, recovery: recoveryDetails)
            } catch {
                failures.append(FileOperationBatchError.uploadFailure(child.lastPathComponent, error: error))
                recoveryDetails += FileOperationBatchError.recoveryDetails(for: error)
            }
        }
        if !failures.isEmpty {
            throw FileOperationBatchError(action: String(localized: "Upload"), succeededCount: succeeded,
                                          failures: failures, warnings: warnings, recoveryDetails: recoveryDetails)
        }
        return warnings
    }

    /// Replaces a remote file or symlink with a local folder through `RemoteDirectoryTransaction`.
    ///
    /// The type change is recoverable, not an atomic swap (ADR 0014).
    /// Existing real folders never take this path. There is no shell `mv` and no rollback.
    ///
    /// - Returns: An empty list, or one warning if the folder was saved but recovery data remains.
    /// - Throws: The errors of `RemoteDirectoryTransaction.upload(localURL:shell:transfer:publish:)`:
    ///   `CocoaError`, ``RemoteOperationError``, ``RemoteUploadRecoveryError``,
    ///   ``RemoteUploadInterruption`` or `CancellationError`.
    private func replaceRemoteEntryWithDirectory(
        localURL: URL, host: RemoteEndpoint, path finalPath: String
    ) async throws -> [String] {
        let transaction = RemoteDirectoryTransaction(destination: finalPath)
        return try await transaction.upload(localURL: localURL, shell: { command in
            let arguments = self.commonOptions() + host.portOptions + ["--", host.sshTarget, command]
            let (status, output, error) = try await self.run(self.sshPath, arguments)
            guard status == 0 else { throw self.friendlyError(host: host, stderr: error) }
            return output
        }, transfer: { source, staged in
            try await self.transferUpload(localURL: source, host: host, path: staged, recursive: false)
        }, publish: { requests in
            await self.sftpBatch(host: host, requests: requests)
        })
    }

    /// Checks whether a remote entry exists, including dangling symlinks.
    ///
    /// Exit status 1 means "does not exist"; any other failure is a connection or SSH error.
    ///
    /// - Throws: ``RemoteOperationError`` if the host is invalid, ssh cannot be started, or the
    ///   remote command fails (message derived from ssh's error output); `CancellationError` if the task is cancelled.
    func remoteExists(host: RemoteEndpoint, path: String) async throws -> Bool {
        try validateHost(host)
        let quoted = RemoteLocation.shellQuote(path)
        let cmd = "test -e \(quoted) || test -L \(quoted)"
        let (status, _, err) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, cmd])
        if status == 0 { return true }
        if status == 1 { return false }
        throw friendlyError(host: host, stderr: err)
    }

    /// Returns a free remote path in `dir` for `name` ("Name 2.ext", "Name 3.ext", …) for the "Rename" conflict resolution.
    ///
    /// Probes one candidate per ssh round trip.
    ///
    /// - Parameters:
    ///   - host: The server.
    ///   - dir: The remote folder.
    ///   - name: The original name whose base gets the counter.
    ///   - reserved: Folded names of all sources at this level, including pending siblings.
    /// - Returns: The first candidate path that does not exist.
    /// - Throws: ``RemoteOperationError`` if no free name is found up to counter 9999 or an existence
    ///   check fails (see `remoteExists`); `CancellationError` if the task is cancelled.
    func freeRemotePath(host: RemoteEndpoint, dir: String, name: String, reserving reserved: Set<String> = []) async throws -> String {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for number in 2..<10_000 {
            try Task.checkCancellation()
            let candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            if reserved.contains(VolumeNameRules.folded(candidate)) { continue }
            let path = (dir as NSString).appendingPathComponent(candidate)
            if try await remoteExists(host: host, path: path) == false { return path }
        }
        throw RemoteOperationError(message: String(localized: "No free name found for “\(name)”."))
    }

    // MARK: - Mutations

    /// Exit status with which the move probe reports "destination already exists".
    ///
    /// The probe reports conflicts without parsing stderr.
    private static let existsExitCode: Int32 = 17

    /// Returns whether an absolute remote path is safe for a mutation (remove, rename, mkdir).
    ///
    /// Rejects an empty or relative path, "/" itself, a NUL byte, and "." or ".." components.
    /// Shell quoting only prevents injection. This check prevents deleting or overwriting
    /// a path above the intended one.
    static func isSafeMutationPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0) else { return false }
        let comps = path.split(separator: "/", omittingEmptySubsequences: true)
        return !comps.isEmpty && !comps.contains(".") && !comps.contains("..")
    }

    private func ensureSafe(_ path: String, action: String) throws {
        guard Self.isSafeMutationPath(path) else {
            throw RemoteOperationError(message: String(localized: "Unsafe remote path — \(action) aborted: “\(path)”"))
        }
    }

    /// Creates a new folder with `mkdir` (not `-p`), so an existing path fails.
    ///
    /// The path runs through the remote shell and is single-quoted.
    ///
    /// - Throws: ``RemoteOperationError`` if the host is invalid, the path is not a safe mutation path,
    ///   ssh cannot be started, or `mkdir` fails (e.g. the path exists); `CancellationError` if the task is cancelled.
    func makeDirectory(host: RemoteEndpoint, path: String) async throws {
        try validateHost(host)
        try ensureSafe(path, action: String(localized: "Create folder"))
        let cmd = "mkdir -- \(RemoteLocation.shellQuote(path))"
        let args = commonOptions() + host.portOptions + ["--", host.sshTarget, cmd]
        let (status, _, err) = try await run(sshPath, args, mutationPaths: [path])
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
    }

    /// Ensures a target folder exists (`mkdir -p`: idempotent, creates intermediate folders).
    ///
    /// The upload destination prompt uses it to create a missing destination folder.
    ///
    /// - Throws: ``RemoteOperationError`` if the host is invalid, the path is not a safe mutation path,
    ///   ssh cannot be started, or `mkdir -p` fails; `CancellationError` if the task is cancelled.
    func ensureDirectory(host: RemoteEndpoint, path: String) async throws {
        try validateHost(host)
        try ensureSafe(path, action: String(localized: "Create destination folder"))
        let cmd = "mkdir -p -- \(RemoteLocation.shellQuote(path))"
        let args = commonOptions() + host.portOptions + ["--", host.sshTarget, cmd]
        let (status, _, err) = try await run(sshPath, args, mutationPaths: [path])
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
    }

    /// Renames a remote entry or moves it to an exact target path on the same host.
    ///
    /// Aborts if the target already exists — no silent overwrite. Identical paths are a no-op.
    ///
    /// - Parameters:
    ///   - host: The server.
    ///   - fromPath: The absolute path of the existing entry.
    ///   - toPath: The exact absolute target path.
    /// - Throws: ``RemoteOperationError`` if the host or a path is invalid, the target exists, the server
    ///   did not confirm the SFTP rename, or SFTP is unavailable; `CancellationError` if the task is cancelled.
    func rename(host: RemoteEndpoint, fromPath: String, toPath: String) async throws {
        try validateHost(host)
        try await moveOne(host: host, fromPath: fromPath, toPath: toPath,
                          conflictName: (toPath as NSString).lastPathComponent, isRename: true)
    }

    /// Moves remote items into another remote folder on the same host.
    ///
    /// One core SFTP rename per item. Per-item failures do not stop the batch.
    ///
    /// - Parameters:
    ///   - items: The remote items; the ".." entry is ignored.
    ///   - host: The server.
    ///   - remoteDirectory: The remote target folder.
    ///   - progress: Called on the main actor before each item.
    /// - Returns: The number of moved items.
    /// - Throws: ``RemoteOperationError`` if the host is invalid; `CancellationError` if the task is
    ///   cancelled; ``FileOperationBatchError`` if at least one item failed.
    @discardableResult
    func move(items: [FileItem], toHost host: RemoteEndpoint, remoteDirectory: String,
              progress: FileOperationService.ProgressCallback?) async throws -> Int {
        try validateHost(host)
        let actionable = items.filter { !$0.isParentEntry }
        let total = actionable.count
        // Strip trailing slash (prevents "/home/x//name"); "/" → "".
        var destDir = remoteDirectory
        while destDir.hasSuffix("/") { destDir.removeLast() }
        var failures: [String] = []
        var moveDetails: [String] = []
        var unconfirmed = Set<Int>()
        var succeeded = 0
        for (index, item) in actionable.enumerated() {
            if Task.isCancelled {
                if !failures.isEmpty { break }
                throw InterruptedRemoteMove.stopping(completed: succeeded, total: total)
            }
            if let progress {
                let snap = OperationProgress(currentItem: index + 1, totalItems: total,
                                             itemName: item.name, bytesDone: 0, bytesTotal: nil)
                await MainActor.run { progress(snap) }
            }
            let srcPath = RemoteLocation.remotePath(for: item.url)
            let destPath = destDir + "/" + item.name
            do {
                try await moveOne(host: host, fromPath: srcPath, toPath: destPath,
                                  conflictName: item.name, isRename: false)
                succeeded += 1
            } catch is CancellationError {
                if !failures.isEmpty { break }
                throw InterruptedRemoteMove.stopping(completed: succeeded, total: total)
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
                if (error as? RemoteOperationError)?.requiresVerification == true {
                    unconfirmed.insert(failures.count - 1)
                } else if failures.count > FileOperationBatchError.shownFailureCount {
                    moveDetails += FileOperationBatchError.recoveryDetails(for: error)
                    if Task.isCancelled, moveDetails.last != error.localizedDescription { moveDetails.append(error.localizedDescription) }
                }
                if Task.isCancelled { break }
            }
        }
        if !failures.isEmpty {
            let remaining = total - succeeded - failures.count
            let warnings = remaining > 0 ? [String(localized: "Move cancelled. Items left to process: \(remaining)")] : []
            throw FileOperationBatchError(action: String(localized: "Move"),
                                          succeededCount: succeeded, failures: failures, warnings: warnings,
                                          recoveryDetails: moveDetails, unconfirmedMoveIndices: unconfirmed)
        }
        return succeeded
    }

    /// Moves one remote entry without overwriting an existing target.
    ///
    /// A read-only probe reports an existing target early. The only mutation
    /// permitted is a core SFTP v3 `RENAME` to the exact path. Its no-replacement
    /// semantics depend on the server. A shell retry could overwrite a later
    /// arrival or silently move the source inside a newly created directory.
    ///
    /// - Throws: ``RemoteOperationError`` if a path is unsafe, the target exists, the server did not
    ///   confirm the rename, or the probe fails; `CancellationError` if the task is cancelled.
    private func moveOne(host: RemoteEndpoint, fromPath: String, toPath: String,
                         conflictName: String, isRename: Bool) async throws {
        // Only byte-identical server paths are a no-op. Preserve the no-overwrite probe
        // even for canonically equivalent spellings: some servers store both entries.
        guard !fromPath.utf8.elementsEqual(toPath.utf8) else { return }
        try ensureSafe(fromPath, action: String(localized: "Move/Rename"))
        try ensureSafe(toPath, action: String(localized: "Move/Rename"))
        try await checkMoveDestination(host: host, path: toPath, conflictName: conflictName)
        try Task.checkCancellation()
        switch await sftpBatch(host: host, requests: [.rename(fromPath, toPath)]) {
        case .committed:
            return
        case .uncertain(let detail):
            if isRename {
                throw RemoteOperationError(message: String(localized:
                    "The server did not confirm renaming “\(fromPath)” to “\(toPath)”. Check both paths before retrying. \(detail)"),
                    requiresVerification: true)
            }
            throw RemoteOperationError(message: String(localized:
                "The server did not confirm moving “\(fromPath)” to “\(toPath)”. Check both paths before retrying. \(detail)"),
                requiresVerification: true)
        case .rejected, .notSent:
            try Task.checkCancellation()
            let reason = isRename
                ? String(localized: "SFTP could not rename “\(fromPath)” to “\(toPath)”.")
                : String(localized: "SFTP could not move “\(fromPath)” to “\(toPath)”.")
            let protection = String(localized: "The operation stopped to avoid overwriting the destination.")
            throw RemoteOperationError(message: "\(reason) \(protection)")
        }
    }

    private func checkMoveDestination(host: RemoteEndpoint, path: String, conflictName: String) async throws {
        let dst = RemoteLocation.shellQuote(path)
        let probe = "if [ -e \(dst) ] || [ -L \(dst) ]; then exit \(Self.existsExitCode); fi"
        let (status, _, err) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, probe])
        if status == Self.existsExitCode {
            throw RemoteOperationError(message: String(localized: "“\(conflictName)” already exists — action aborted."))
        }
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
    }

    private func sftpBatch(host: RemoteEndpoint, requests: [SFTPRename.Request]) async -> SFTPRename.Outcome {
        if let runner = publicationRunner { return await runner(host, requests) }
        // An injected test transport must never accidentally contact a host.
        guard commandRunner == nil else { return .notSent("No injected SFTP publication transport") }
        let arguments = commonOptions() + host.portOptions + ["-T", "-s", "--", host.sshTarget, "sftp"]
        return await SFTPRename.perform(executable: sshPath, arguments: arguments, requests: requests)
    }

    /// Deletes remote items permanently; the server has no Trash.
    ///
    /// One `rm -rf` removes all paths. The paths go through the remote shell and are single-quoted;
    /// `--` separates options from paths. Every path is validated first (`isSafeMutationPath(_:)`).
    /// If one is unsafe, nothing is deleted.
    ///
    /// - Parameters:
    ///   - items: The remote items; the ".." entry is ignored.
    ///   - host: The server.
    /// - Returns: The number of items passed to `rm`; `0` if there is nothing to delete.
    /// - Throws: ``RemoteOperationError`` if the host is invalid or a path is unsafe (nothing is deleted),
    ///   ssh cannot be started, or the remote command fails (message derived from ssh's error output);
    ///   `CancellationError` if the task is cancelled.
    @discardableResult
    func delete(items: [FileItem], host: RemoteEndpoint) async throws -> Int {
        try validateHost(host)
        let actionable = items.filter { !$0.isParentEntry }
        guard !actionable.isEmpty else { return 0 }
        let paths = actionable.map { RemoteLocation.remotePath(for: $0.url) }
        for path in paths { try ensureSafe(path, action: String(localized: "Delete")) }
        let quoted = paths.map { RemoteLocation.shellQuote($0) }.joined(separator: " ")
        let cmd = "rm -rf -- \(quoted)"
        let args = commonOptions() + host.portOptions + ["--", host.sshTarget, cmd]
        let (status, _, err) = try await run(sshPath, args, mutationPaths: paths)
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
        return actionable.count
    }

    // MARK: - Path helper

    /// Returns the parent path of an absolute remote path.
    ///
    /// "/home/x" → "/home", "/x" → "/". A trailing slash is ignored; a path without a parent returns "/".
    static func parentPath(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path != "/" ? String(path.dropLast()) : path
        guard trimmed != "/", let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : parent
    }
}

// MARK: - Upload helpers

private extension RemoteFileService {
    /// The kind of an upload target; the raw values are the exit statuses of the probe in `uploadTarget(host:path:)`.
    enum UploadTargetKind: Int32 {
        case directory = 20, linkedDirectory = 21, other = 22, missing = 23
    }

    func transferUpload(localURL: URL, host: RemoteEndpoint, path: String, recursive: Bool) async throws {
        try Task.checkCancellation()
        let target = "\(host.scpTarget):\(path)"
        let recursive = recursive ? ["-r"] : []
        // No -p: it would give the staged file the local mode bits (e.g. 0666)
        // until finalization, open to other users on the server. The
        // transaction sets the modification time itself.
        let args = commonOptions() + host.portOptions + recursive + ["--", localURL.path, target]
        let (status, _, err) = try await run(scpPath, args)
        guard status == 0 else { throw friendlyError(host: host, stderr: err) }
    }

    /// Returns the kind of the remote entry at `path` and, for an existing non-folder entry, its modification time.
    ///
    /// The time has fractions of a second and comes from GNU or BSD `stat`; for a symlink it is the link's own time.
    /// It is `nil` when the server cannot report it. The file is then replaced without the newer-file question.
    ///
    /// - Throws: ``RemoteOperationError`` if ssh cannot be started, its output cannot be read, or the probe
    ///   ends with an unexpected status (message derived from ssh's error output);
    ///   `CancellationError` if the task is cancelled.
    func uploadTarget(host: RemoteEndpoint, path: String) async throws -> (kind: UploadTargetKind, modified: Date?) {
        let quoted = RemoteLocation.shellQuote(path)
        let command = """
        if [ -d \(quoted) ]; then
          if [ -L \(quoted) ]; then exit 21; else exit 20; fi
        elif [ -e \(quoted) ] || [ -L \(quoted) ]; then
          LC_ALL=C stat -c %.9Y -- \(quoted) 2>/dev/null || LC_ALL=C stat -f %.9Fm \(quoted) 2>/dev/null
          exit 22
        else exit 23; fi
        """
        let (status, output, error) = try await run(sshPath, commonOptions() + host.portOptions + ["--", host.sshTarget, command])
        guard let kind = UploadTargetKind(rawValue: status) else { throw friendlyError(host: host, stderr: error) }
        let seconds = String(bytes: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (kind, kind == .other ? seconds.flatMap { Double($0) }.map(Date.init(timeIntervalSince1970:)) : nil)
    }

    /// Returns the upload path for a file inside a merge, asking first if the remote file is newer.
    ///
    /// If the remote file is not newer, the result is `remotePath`.
    /// Otherwise `gate` asks the user: Overwrite gives `remotePath`, Rename a free name next to it, Skip `nil`.
    ///
    /// - Throws: `CancellationError` if the user cancels in the dialog; the errors of
    ///   `freeRemotePath(host:dir:name:reserving:)` for Rename.
    func newerFileTarget(localURL: URL, host: RemoteEndpoint, remotePath: String, remoteModified: Date?,
                         gate: FileOperationService.NewerFileGate, reserving reserved: Set<String>) async throws -> String? {
        // scp sends the bytes of the link target. So the comparison uses the
        // target's date, and the dialog shows the target's metadata.
        let source = localURL.resolvingSymlinksInPath()
        let local = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.modificationDate]
        guard FileOperationService.isNewer(remoteModified, than: local as? Date) else { return remotePath }
        let destination = RemoteLocation.url(host: host, path: remotePath) ?? localURL
        switch try await gate.decide(source: source, destination: destination) {
        case .overwrite: return remotePath
        case .skip: return nil
        case .rename:
            let path = remotePath as NSString
            return try await freeRemotePath(host: host, dir: path.deletingLastPathComponent,
                                            name: path.lastPathComponent, reserving: reserved)
        }
    }
}
