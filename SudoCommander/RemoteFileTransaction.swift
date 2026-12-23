import Foundation

/// Uploads a regular file to an exact remote path by staging it next to the target and publishing it with one SFTP request.
///
/// An existing entry is replaced by an atomic rename (`posix-rename@openssh.com`).
/// A new file is published as a hard link, which fails if a target appeared in the meantime.
/// Cleanup then removes the staged name.
/// The final entry is never opened for writing.
/// An existing file keeps its owner, group and mode, as if its content had been overwritten in place;
/// the modification time comes from the local file.
/// A symlink or hard link at the destination is replaced as an entry, not written through, as in local atomic copies.
struct RemoteFileTransaction: Sendable {
    /// Runs a script in the remote shell and returns its standard output; throws if the command fails.
    typealias Shell = @Sendable (String) async throws -> Data
    /// Copies the local file to the given remote staging path.
    typealias Transfer = @Sendable (String) async throws -> Void
    /// Publishes the staged file (source) at the destination.
    ///
    /// With the flag `true` it replaces an existing entry by rename; with `false` it creates a no-clobber hard link.
    typealias Rename = @Sendable (String, String, Bool) async -> SFTPRename.Outcome

    /// The exact remote path the file is published to.
    let destination: String
    /// The private remote folder holding the snapshot of the previous entry.
    let recoveryDirectory: String
    /// The remote file that receives the uploaded bytes before the rename.
    let stagingPath: String
    private let editor: RemoteEditorBinding?

    /// An acknowledged rename is a successful save, even when cleanup or a later recheck fails.
    struct Publication: Sendable {
        let warnings: [String]
        let stage: RemoteEditorBinding.Stamp?
    }

    /// Creates a transaction with unique recovery and staging paths in the destination's parent folder.
    ///
    /// - Parameters:
    ///   - destination: The absolute remote path to write.
    ///   - editor: An optional editor-only identity check. Ordinary uploads replace links as entries.
    init(destination: String, editor: RemoteEditorBinding? = nil) {
        self.destination = destination
        self.editor = editor
        let parent = RemoteFileService.parentPath(destination)
        let token = UUID().uuidString
        recoveryDirectory = (parent as NSString).appendingPathComponent(".sudocommander-recovery-\(token)")
        stagingPath = (parent as NSString).appendingPathComponent(".sudocommander-write-\(token)")
    }

    /// Uploads a local regular file and publishes it at `destination`.
    ///
    /// Snapshots an existing file or symlink into `recoveryDirectory` and transfers the bytes to `stagingPath`.
    /// It then sets the staged file's mode and modification time and publishes it with `rename`.
    /// A lost reply is reported as uncertain; recovery data is then kept, never rolled back.
    ///
    /// - Parameters:
    ///   - localURL: The local file to upload; symlinks are resolved for the type check.
    ///   - requireNew: Keep a free or renamed destination create-only through publication.
    ///   - shell: Runs the preparation, finalization and cleanup scripts on the host.
    ///   - transfer: Copies the local file to the staging path.
    ///   - rename: Publishes the staged file; must wait for an authoritative reply.
    /// - Returns: The confirmed publication, with cleanup warnings if needed and the stage identity for an editor.
    /// - Throws: `CocoaError` if `localURL` is not a file URL or its attributes cannot be read.
    ///   ``RemoteOperationError`` if the source is not a regular file, `destination` is not a safe
    ///   mutation path, or the server refused the rename. ``RemoteUploadRecoveryError`` if
    ///   preparation fails, cleanup fails, or the rename outcome is uncertain. `CancellationError` if the
    ///   task is cancelled before preparation starts or between the transfer steps before the rename;
    ///   a cancellation during preparation is reported as ``RemoteUploadRecoveryError`` instead.
    ///   Errors from `transfer` or the finalization `shell` call are
    ///   rethrown after the staged data was cleaned up.
    func upload(localURL: URL, requireNew: Bool = false, shell: @escaping Shell,
                transfer: Transfer, rename: Rename) async throws -> Publication {
        try Task.checkCancellation()
        guard localURL.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.resolvingSymlinksInPath().path)
        guard localURL.isFileURL, attributes[.type] as? FileAttributeType == .typeRegular,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              RemoteFileService.isSafeMutationPath(destination) else {
            throw RemoteOperationError(message: String(localized: "Only regular local files can be uploaded transactionally."))
        }
        let reply: Data
        do {
            reply = try await shell(prepareScript)
        } catch {
            // Without the script's acknowledgement, the staging and recovery
            // paths may belong to someone else: an exclusive create may have
            // failed on them. Never delete them, and never retry preparation.
            throw recoveryError(detail: error.localizedDescription)
        }
        if editor != nil, reply == Data("editor-changed".utf8) { throw RemoteEditorBinding.changed }
        guard let kind = String(bytes: reply, encoding: .utf8), ["new", "file", "link"].contains(kind) else {
            throw recoveryError(detail: CocoaError(.fileReadCorruptFile).localizedDescription)
        }

        var staged: RemoteEditorBinding.Stamp?
        do {
            try Task.checkCancellation()
            // Preparation owns the temporary files now. Reject a concurrent writer
            // here, before transferring bytes, so normal cleanup still runs. For
            // kind "new" the final hard link also rejects a later collision.
            if requireNew && kind != "new" {
                throw RemoteOperationError(message: String(localized: "Destination already exists: \(destination)"))
            }
            if editor != nil, kind != "file" { throw RemoteEditorBinding.changed }
            try await transfer(stagingPath)
            try Task.checkCancellation()
            let output = try await shell(finalizeScript(newFileMode: permissions.intValue & 0o777,
                                                       modified: attributes[.modificationDate] as? Date))
            if editor != nil {
                guard let raw = String(bytes: output, encoding: .utf8), raw.last == "\n",
                      let stamp = RemoteEditorBinding.Stamp(String(raw.dropLast())) else { throw RemoteEditorBinding.changed }
                staged = stamp
            }
            try Task.checkCancellation()
        } catch {
            do { try await cleanup(shell: shell) } catch { throw recoveryError(detail: error.localizedDescription) }
            throw error
        }

        // The rename can still stop before dispatch. Once sent, it waits for
        // the authoritative reply; a late cancellation cannot undo a success.
        let replacing = kind != "new"
        let outcome = await rename(stagingPath, destination, replacing)
        return try await finish(outcome, replacing: replacing, staged: staged, shell: shell)
    }

    private func finish(_ outcome: SFTPRename.Outcome, replacing: Bool, staged: RemoteEditorBinding.Stamp?,
                        shell: @escaping Shell) async throws -> Publication {
        switch outcome {
        case .committed:
            do { try await cleanup(shell: shell) } catch {
                let recovery = recoveryDirectory, path = stagingPath, detail = error.localizedDescription
                let warning = String(localized:
                    "File saved, but recovery data could not be removed: \(recovery) and \(path). \(detail)")
                return Publication(warnings: [warning], stage: staged)
            }
            return Publication(warnings: [], stage: staged)
        case .notSent(let detail), .rejected(_, let detail):
            do { try await cleanup(shell: shell) } catch { throw recoveryError(detail: error.localizedDescription) }
            if case .notSent = outcome { try Task.checkCancellation() }
            throw RemoteOperationError(message: replacing
                ? String(localized: "Remote file replacement was refused: \(detail)")
                : String(localized: "Remote file creation was refused: \(detail)"))
        case .uncertain(let detail):
            // The old snapshot and any remaining staged bytes are evidence for
            // recovery. Do not retry, roll back or infer failure from existence.
            let recovery = recoveryDirectory
            let staged = stagingPath
            throw RemoteUploadRecoveryError(message: String(localized:
                "Save outcome uncertain: \(destination). Do not retry automatically. Recovery: \(recovery); staged: \(staged). \(detail)"))
        }
    }

    private func recoveryError(detail: String) -> RemoteUploadRecoveryError {
        RemoteUploadRecoveryError(message: String(localized:
            "Upload did not complete safely. Check recovery data at \(recoveryDirectory) and \(stagingPath). \(detail)"))
    }

    private func cleanup(shell: @escaping Shell) async throws {
        let command = "rm -f -- \(RemoteLocation.shellQuote(stagingPath)) && rm -rf -- \(RemoteLocation.shellQuote(recoveryDirectory))"
        // Runs in a detached task, so it still runs after cancellation.
        // Callers use it only after preparation acknowledged ownership: before
        // the rename, or after a definite rename outcome, never after an uncertain one.
        _ = try await Task.detached { try await shell(command) }.value
    }

    /// Shell definitions shared by the scripts: quoted paths and GNU or BSD variants of the helpers.
    ///
    /// Every user path is quoted once; all other names and modes are internal.
    /// The GNU/BSD probe (`stat -c` or `stat -f` on the parent) runs before any target mutation.
    /// The scripts compare owner and group numerically after copying, because Darwin `cp -p` can
    /// silently fail to preserve ownership.
    /// `-R -P` keeps `cp` from following a source symlink swapped in by a race.
    private var prelude: String {
        """
        set -eu
        LC_ALL=C; export LC_ALL
        dst=\(RemoteLocation.shellQuote(destination))
        recovery=\(RemoteLocation.shellQuote(recoveryDirectory))
        stage=\(RemoteLocation.shellQuote(stagingPath))
        parent=\(RemoteLocation.shellQuote(RemoteFileService.parentPath(destination)))
        if stat -c '%d' -- "$parent" >/dev/null 2>&1; then
          snapshot() { stat -c '%d:%i:%u:%g:%a:%s:%.9Y:%.9Z' -- "$1"; }
          clone() { cp -R -P --preserve=mode,ownership,timestamps,xattr -- "$1" "$2"; }
        else
          stat -f '%d' "$parent" >/dev/null
          snapshot() { stat -f '%d:%i:%u:%g:%Lp:%z:%.9Fm:%.9Fc' "$1"; }
          clone() { cp -RpP "$1" "$2"; }
        fi
        owners() { snapshot "$1" | awk -F: '{print $3 ":" $4}'; }
        mode() { snapshot "$1" | awk -F: '{print $5}'; }
        regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
        """
    }

    /// The shell script that snapshots the destination and reserves the staging file.
    ///
    /// It prints the destination kind: `new` (absent), `file` (regular file, copied into the stage)
    /// or `link` (symlink). An editor mismatch is acknowledged before reserving anything.
    /// Any other existing entry exits with status 70.
    var prepareScript: String {
        prelude + "\n" + (editor.map { $0.guardScript + "\n" } ?? "") + """
        remote_umask=$(umask)
        umask 077
        mkdir -m 700 -- "$recovery"
        stage_owned=no
        ready=no
        trap 'if [ "$ready" != yes ]; then
          if [ "$stage_owned" = yes ]; then rm -f -- "$stage"; fi
          rm -rf -- "$recovery"
        fi' 0
        (set -C; : > "$stage")
        stage_owned=yes
        printf '%s' "$remote_umask" > "$recovery/umask"
        if [ -L "$dst" ]; then
          kind=link
          snapshot "$dst" > "$recovery/before"
          clone "$dst" "$recovery/original"
        elif regular "$dst"; then
          kind=file
          snapshot "$dst" > "$recovery/before"
          clone "$dst" "$recovery/original"
          regular "$recovery/original"
          clone "$recovery/original" "$stage"
          regular "$stage"
          [ "$(owners "$stage")" = "$(owners "$dst")" ]
          saved_mode=$(mode "$dst")
          printf '%s' "$saved_mode" > "$recovery/mode"
          chmod 0600 "$stage"
        elif [ -e "$dst" ]; then
          exit 70
        else
          kind=new
        fi
        printf '%s' "$kind" > "$recovery/kind"
        ready=yes
        printf '%s' "$kind"
        """
    }

    /// Builds the shell script that re-validates the destination and sets the staged file's mode.
    ///
    /// The destination must still match the preparation snapshot. An existing file keeps its saved
    /// mode; a new file or a replaced symlink gets `newFileMode` filtered by the remote umask.
    ///
    /// The staged file also gets the local file's modification time (GNU `touch -d @…`,
    /// otherwise BSD's ISO form). A server that refuses it keeps the upload time.
    /// That is not an error; the next merge may ask about the file once more.
    ///
    /// - Parameters:
    ///   - newFileMode: The local file's permission bits (`0o777` mask).
    ///   - modified: The local file's modification time; `nil` keeps the upload time.
    /// - Returns: The script; it fails with a non-zero status if any check fails.
    func finalizeScript(newFileMode: Int, modified: Date? = nil) -> String {
        let maskedNewMode = newFileMode & 0o777
        return prelude + "\n" + """
        oct() { r=0; s=$1; while [ -n "$s" ]; do d=${s%"${s#?}"}; r=$((r * 8 + d)); s=${s#?}; done; printf '%d' "$r"; }
        regular "$stage"
        kind=$(cat "$recovery/kind")
        remote_umask=$(cat "$recovery/umask")
        case "$remote_umask" in ''|*[!0-7]*) exit 71;; esac
        new_mode=$(printf '%o' "$((\(maskedNewMode) & ~$(oct "$remote_umask") & 511))")
        if [ "$kind" = new ]; then
          [ ! -e "$dst" ] && [ ! -L "$dst" ]
          expected_mode=$new_mode
        else
          if [ "$(snapshot "$dst")" != "$(cat "$recovery/before")" ]; then
            \(editor == nil ? "exit 1" : "printf editor-changed; exit 0")
          fi
          if [ "$kind" = file ]; then
            regular "$dst"
            [ "$(owners "$stage")" = "$(owners "$dst")" ]
            saved_mode=$(cat "$recovery/mode")
            case "$saved_mode" in ''|*[!0-7]*) exit 71;; esac
            expected_mode=$(printf '%o' "$(($(oct "$saved_mode") & 511))")
          else
            [ "$kind" = link ] && [ -L "$dst" ]
            expected_mode=$new_mode
          fi
        fi
        \(Self.stampCommand(modified))
        chmod -- "$expected_mode" "$stage"
        [ "$(mode "$stage")" = "$expected_mode" ]
        """ + (editor.map { "\n" + $0.guardScript + "\n" + #"snapshot "$stage""# } ?? "")
    }

    /// Returns the shell command that sets the staged file's modification time.
    ///
    /// A refusal is ignored. Without a date the command is `:`, a no-op.
    static func stampCommand(_ modified: Date?) -> String {
        guard let modified else { return ":" }
        let epoch = String(format: "%.6f", modified.timeIntervalSince1970)
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // "2026-10-10T12:00:34.123Z" — BSD touch -d takes it, GNU takes "@epoch".
        let iso = formatter.string(from: modified)
        return "touch -m -d '@\(epoch)' -- \"$stage\" 2>/dev/null || touch -m -d '\(iso)' \"$stage\" 2>/dev/null || :"
    }
}
