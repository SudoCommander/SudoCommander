// Archive packing and unpacking, and the read-only archive browser (a virtual
// file system); kept apart from FileOperationService.swift.
// One file on purpose: the browsing extension calls private helpers such as
// `utf8Env()`, and Swift's `private` is file-scoped.
import Foundation
import Darwin

// MARK: - Archive handling (pack / unpack)

/// An archive operation's user-facing error: a validation message or the tool's cleaned stderr.
struct ArchiveError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Packs, extracts and lists archives with the command-line tools that ship with macOS.
///
/// `/usr/bin/tar` (bsdtar, libarchive) handles ZIP and tar archives;
/// `/usr/bin/gunzip` handles a single `.gz` file. Packing and extracting run
/// asynchronously and terminate the child process when the Swift task is cancelled.
enum ArchiveService {
    /// Supported archive families: ZIP, tar and a single gzip-compressed file.
    enum Kind { case zip, tar, gz }   // tar covers tar/tgz/tbz/txz (bsdtar autodetect)

    /// Detects supported archives by extension.
    ///
    /// - Returns: The archive kind, or `nil` for any other format (e.g. .7z, .rar).
    static func kind(for url: URL) -> Kind? {
        let n = url.lastPathComponent.lowercased()
        if n.hasSuffix(".zip") { return .zip }
        if n.hasSuffix(".tar") || n.hasSuffix(".tar.gz") || n.hasSuffix(".tgz")
            || n.hasSuffix(".tar.bz2") || n.hasSuffix(".tbz") || n.hasSuffix(".tbz2")
            || n.hasSuffix(".tar.xz") || n.hasSuffix(".txz") { return .tar }
        if n.hasSuffix(".gz") { return .gz }   // single .gz file (checked against tar)
        return nil
    }

    /// Returns whether `url` has an extension this service can list and extract.
    static func isSupported(_ url: URL) -> Bool { kind(for: url) != nil }

    /// Packs the (local) `items` — which share the same parent folder — into a
    /// new ZIP.
    ///
    /// Entries carry relative names, so the archive holds no absolute paths. The
    /// ZIP is written to a hidden temporary sibling first and then renamed onto
    /// `destinationZip` without replacing anything that exists there.
    ///
    /// - Parameters:
    ///   - items: The local files and folders to pack; all must share one parent folder.
    ///   - destinationZip: The local URL of the new ZIP; must not exist yet.
    ///   - exclusiveDirectory: An already approved destination directory descriptor.
    ///     When supplied, require an atomic exclusive rename on that directory.
    ///   - beforePublish: Optional hook that runs after `tar` succeeds and before the
    ///     rename; throwing from it aborts the operation.
    /// - Throws: ``ArchiveError`` if a URL is not local, `items` is empty or spans several
    ///   folders, the destination already exists (also when created concurrently), the
    ///   temporary file cannot be created or renamed, or `tar` fails.
    ///   `CancellationError` when the task is cancelled. Errors from closing the
    ///   temporary file and from `beforePublish` are rethrown.
    static func pack(items: [URL], to destinationZip: URL, exclusiveDirectory: Int32? = nil,
                     beforePublish: (() throws -> Void)? = nil) async throws {
        guard destinationZip.isFileURL, items.allSatisfy(\.isFileURL) else {
            throw ArchiveError(message: String(localized: "Archive operations require local file paths."))
        }
        guard let first = items.first else {
            throw ArchiveError(message: String(localized: "No items selected to compress."))
        }
        let parent = first.deletingLastPathComponent()
        guard items.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL }) else {
            throw ArchiveError(message: String(localized: "Compress: please select items from ONE folder only (no search results)"))
        }
        // The "./" prefix keeps a leading "@" literal: `--` ends the options, but
        // bsdtar would still read "@name" as "include that archive's contents".
        // The `-s` substitution below strips the prefix from the stored names.
        let names = items.map { "./" + $0.lastPathComponent }
        let directory = destinationZip.deletingLastPathComponent()
        let leaf = destinationZip.lastPathComponent
        // A drop folder can allow creating an entry without listing its contents.
        let folder = exclusiveDirectory.map { fcntl($0, F_DUPFD_CLOEXEC, 0) }
            ?? open(directory.path, O_SEARCH | O_CLOEXEC)
        guard folder >= 0 else { throw ArchiveError(message: POSIXFileSystem.reason(for: errno)) }
        defer { close(folder) }
        var existing = stat()
        guard !leaf.isEmpty, !leaf.contains("/"), !leaf.contains("\0"),
              fstatat(folder, leaf, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw ArchiveError(message: String(localized: "Destination archive already exists: \(destinationZip.lastPathComponent)"))
        }
        // Reserve a sibling exclusively. Creation in the actual target folder
        // preserves its inherited ACLs, unlike an external replacement directory.
        let temporary = ".sudocommander-archive-\(UUID().uuidString).tmp"
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else {
            throw ArchiveError(message: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)).localizedDescription)
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // exFAT assigns a different inode when the empty file first receives
        // data. Keep a reference to our file across writer close and recheck
        // its current identity, even after tar failed partway through.
        let pin = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        func ownsStage(_ handle: Int32, unchangedSince completed: stat? = nil) -> Bool {
            var owned = stat(), actual = stat()
            guard fstat(handle, &owned) == 0,
                  fstatat(folder, temporary, &actual, AT_SYMLINK_NOFOLLOW) == 0,
                  actual.st_dev == owned.st_dev, actual.st_ino == owned.st_ino, actual.st_mode & S_IFMT == S_IFREG else { return false }
            guard let completed else { return true }
            return actual.st_dev == completed.st_dev && actual.st_ino == completed.st_ino
                && actual.st_size == completed.st_size
                && actual.st_ctimespec.tv_sec == completed.st_ctimespec.tv_sec
                && actual.st_ctimespec.tv_nsec == completed.st_ctimespec.tv_nsec
                && actual.st_mtimespec.tv_sec == completed.st_mtimespec.tv_sec
                && actual.st_mtimespec.tv_nsec == completed.st_mtimespec.tv_nsec
        }
        var published = false
        defer {
            // If duplication failed we never handed the writer to tar.
            if !published, ownsStage(pin >= 0 ? pin : descriptor) { unlinkat(folder, temporary, 0) }
            try? output.close()
            if pin >= 0 { close(pin) }
        }
        guard pin >= 0 else { throw ArchiveError(message: POSIXFileSystem.reason(for: errno)) }
        let proc = Process()
        // libarchive (bsdtar) instead of Apple's Info-ZIP `zip`: Apple's zip
        // has no Unicode support and never sets the UTF-8 name flag (bit 11),
        // so every non-ASCII name (e.g. "Résumé", "ß") arrives garbled as CP437
        // on Windows and Linux. bsdtar sets the flag on every entry, stores
        // symlinks as symlinks, keeps modification dates and deflates files.
        // --no-mac-metadata/--no-xattrs: no `._` AppleDouble entries. `--` ends
        // the option list, so a name with a leading "-" is not read as an option.
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.currentDirectoryURL = parent
        proc.standardOutput = output
        // If the target lies inside a selected source folder, never include our
        // own growing staging file; this call reserved its UUID name. The `S`
        // flag on `-s` stops bsdtar from rewriting symlink targets starting with "./".
        proc.arguments = ["--format", "zip", "--no-mac-metadata", "--no-xattrs",
                          "--exclude", temporary, "-s", "|^\\./||S", "-cf", "-", "--"] + names
        try await run(proc, verb: String(localized: "Compress"))
        // The pin keeps the file open. Surface deferred write errors before
        // publishing instead of relying on the last close to report them.
        try output.synchronize()
        var completed = stat()
        guard fstat(descriptor, &completed) == 0, completed.st_size > 0 else {
            throw ArchiveError(message: String(localized: "The archive or destination folder changed during compression."))
        }
        try output.close()
        try beforePublish?()
        try Task.checkCancellation()
        // Never follow a replaced parent during publication or cleanup. Only the
        // ordinary dialog may use the compatibility path on volumes without RENAME_EXCL.
        var pinned = stat()
        var current = stat()
        guard ownsStage(pin, unchangedSince: completed), fstat(folder, &pinned) == 0, stat(directory.path, &current) == 0,
              pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else {
            throw ArchiveError(message: String(localized: "The archive or destination folder changed during compression."))
        }
        try publishArchive(temporary, in: folder, to: destinationZip, allowFallback: exclusiveDirectory == nil)
        published = true
    }

    private static func publishArchive(_ temporary: String, in folder: Int32, to destinationZip: URL,
                                       allowFallback: Bool) throws {
        let directory = destinationZip.deletingLastPathComponent()
        let leaf = destinationZip.lastPathComponent
        if renameatx_np(folder, temporary, folder, leaf, UInt32(RENAME_EXCL)) == 0 { return }
        let failure = errno
        if failure == EEXIST {
            throw ArchiveError(message: String(localized: "Destination archive already exists: \(destinationZip.lastPathComponent)"))
        }
        if !allowFallback, failure == ENOTSUP || failure == EINVAL {
            let command = String(localized: "Compress (ZIP)")
            throw ArchiveError(message: String(localized: "This volume cannot safely create a ZIP with Copilot. Use “\(command)” instead."))
        }
        guard failure == ENOTSUP || failure == EINVAL else {
            throw ArchiveError(message: POSIXFileSystem.reason(for: failure))
        }
        do {
            try POSIXFileSystem.rename(directory.appendingPathComponent(temporary), toParent: directory, name: leaf)
        } catch let error as POSIXFileSystemError where error.code == EEXIST {
            throw ArchiveError(message: String(localized:
                "Destination archive already exists: \(destinationZip.lastPathComponent)"))
        } catch {
            throw ArchiveError(message: error.localizedDescription)
        }
    }

    /// Unpacks `archive` into `destinationDir` (the folder is created); a single `.gz`
    /// file is decompressed to `destinationDir` as a file instead.
    ///
    /// `destinationDir` must not exist yet; on failure or cancellation it is removed again.
    ///
    /// - Parameters:
    ///   - archive: The local archive file.
    ///   - destinationDir: The new folder that receives the extracted content — for a
    ///     `.gz` file, the decompressed file itself.
    ///   - beforeGzipPublish: Test hook for a `.gz` file: runs after the decompression
    ///     and before the file gets its final name.
    /// - Throws: ``ArchiveError`` if a URL is not local, the format is unsupported, the
    ///   destination folder already exists, the output file of a `.gz` cannot be
    ///   created, or the extraction tool fails. `CancellationError` when the task is
    ///   cancelled. Other errors from creating the destination folder are rethrown.
    static func extract(archive: URL, to destinationDir: URL,
                        beforeGzipPublish: (() throws -> Void)? = nil) async throws {
        guard archive.isFileURL, destinationDir.isFileURL else {
            throw ArchiveError(message: String(localized: "Archive operations require local file paths."))
        }
        guard let kind = kind(for: archive) else {
            throw ArchiveError(message: String(localized: "Unsupported archive format: \(archive.lastPathComponent)"))
        }
        if kind == .gz {
            // A single compressed file: `destinationDir` is the output file.
            // "notes.txt.gz" becomes "notes.txt" next to the other items, not a
            // folder "notes.txt" with the file inside.
            try await extractGzip(archive, to: destinationDir, beforePublish: beforeGzipPublish)
            return
        }
        // Fail instead of silently reusing a pre-existing folder: the failure
        // cleanup below deletes destinationDir, and it must never delete a
        // directory this call did not create. Callers
        // always pass fresh names via freeLocalURL/UUID staging dirs.
        do {
            try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw ArchiveError(message: String(localized: "Destination folder already exists: \(destinationDir.lastPathComponent)"))
        }
        var completed = false
        defer {
            if !completed {
                POSIXFileSystem.makeRemovable(destinationDir)
                try? FileManager.default.removeItem(at: destinationDir)
            }
        }
        // Use the same libarchive reader as the browser. This also handles
        // valid ZIPs with a prepended header without unzip's fatal warning.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-x", "-f", archive.path, "-C", destinationDir.path]
        try await run(proc, verb: String(localized: "Extract"))
        completed = true
    }

    /// Unpacks `archive` into the new folder `directory`, each entry under the path that
    /// `listEntries(archive:)` reports.
    ///
    /// A single `.gz` file lands in `directory` as well, unlike `extract(archive:to:)`,
    /// which writes it as the file itself. Copy-out finds the selected entries by these
    /// paths. `directory` must not exist yet; on failure or cancellation it is removed again.
    ///
    /// - Parameters:
    ///   - archive: The local archive file.
    ///   - directory: The new folder that receives the entries.
    /// - Throws: The errors of `extract(archive:to:)`.
    static func extractListedEntries(of archive: URL, into directory: URL) async throws {
        guard kind(for: archive) == .gz else {
            try await extract(archive: archive, to: directory)
            return
        }
        guard archive.isFileURL, directory.isFileURL else {
            throw ArchiveError(message: String(localized: "Archive operations require local file paths."))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw ArchiveError(message: String(localized: "Destination folder already exists: \(directory.lastPathComponent)"))
        }
        do {
            try await extractGzip(archive, to: directory.appendingPathComponent(gzipEntryName(of: archive)))
        } catch {
            // This call's own folder; extractGzip already removed its partial file.
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// The single entry of a `.gz` file: the archive's name without ".gz".
    private static func gzipEntryName(of archive: URL) -> String {
        let name = String(archive.lastPathComponent.dropLast(3))
        if name.isEmpty || name == "." || name == ".." {
            return String(localized: "extracted")
        }
        return name
    }

    /// Top-level entries that archivers add on their own: Finder's folder settings
    /// and the AppleDouble folder of Mac ZIPs.
    ///
    /// Exact names: anything else beside a root folder, dotfiles included, is content.
    private static let archiveMetadataNames: Set<String> = [".DS_Store", "__MACOSX"]

    /// Lifts an archive's single root folder out of the extraction folder.
    ///
    /// "proj.zip" that contains only "proj/…" would otherwise unpack to
    /// "proj/proj/…"; Finder uses the root folder as the result. The
    /// folder moves next to `extractionDir` under its own name (a free one on
    /// collision). The extraction folder goes away only when it holds nothing but
    /// Finder metadata (`.DS_Store`, `__MACOSX`) — it is never deleted recursively.
    ///
    /// - Parameters:
    ///   - extractionDir: The folder `extract(archive:to:)` filled.
    ///   - afterParking: Test hook that runs once the extraction folder is parked
    ///     under its staging name, before the root folder moves.
    /// - Returns: The lifted folder, or `extractionDir` when the top level holds more
    ///   than one entry besides Finder metadata, or a file or link; also when the
    ///   extraction folder or the root folder cannot be moved (a read-only folder
    ///   cannot change its parent).
    /// - Throws: Errors from listing the extraction folder; ``ArchiveError`` naming
    ///   the staging folder that holds the content when the root folder could not be
    ///   moved and the extraction folder could not get its name back either.
    static func liftingSingleRootFolder(of extractionDir: URL, afterParking: (() -> Void)? = nil) throws -> URL {
        let fm = FileManager.default
        let topLevel = try fm.contentsOfDirectory(at: extractionDir, includingPropertiesForKeys: [.isDirectoryKey])
        let metadataNames = topLevel.map(\.lastPathComponent).filter(archiveMetadataNames.contains)
        let entries = topLevel.filter { !archiveMetadataNames.contains($0.lastPathComponent) }
        guard entries.count == 1, let root = entries.first,
              (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            return extractionDir
        }
        let parent = extractionDir.deletingLastPathComponent()
        let rootName = POSIXFileSystem.storedName(of: root)
        let extractionName = POSIXFileSystem.storedName(of: extractionDir)
        // The lifted folder may carry the extraction folder's own name: park
        // the extraction folder under a staging name first. Nothing has moved
        // when that fails, and the nested result is complete.
        let staging = parent.appendingPathComponent(FileOperationService.temporarySiblingName(for: extractionDir.lastPathComponent))
        guard (try? POSIXFileSystem.rename(extractionDir, toParent: parent, name: staging.lastPathComponent)) != nil else {
            return extractionDir
        }
        afterParking?()
        let target: URL
        do {
            target = try AppViewModel.freeLocalURL(dir: parent, name: rootName)
            try POSIXFileSystem.rename(staging.appendingPathComponent(root.lastPathComponent), toParent: parent,
                                       name: POSIXFileSystem.name(target.lastPathComponent, like: rootName))
        } catch {
            // Everything is extracted, only the lift failed (EACCES for a read-only
            // root folder): the nested result stands — unless it cannot get its name back.
            do {
                try POSIXFileSystem.rename(staging, toParent: parent, name: extractionName)
            } catch {
                throw ArchiveError(message: error.localizedDescription + "\n"
                    + String(localized: "The extracted content is in “\(staging.path)”."))
            }
            return extractionDir
        }
        // Only metadata is left. rmdir never removes content: whatever could not
        // be removed stays in the hidden staging folder.
        for name in metadataNames {
            try? fm.removeItem(at: staging.appendingPathComponent(name))
        }
        _ = staging.withUnsafeFileSystemRepresentation { $0.map { rmdir($0) } }
        return target
    }

    /// Decompresses a single `.gz` file into `outURL` (`gunzip -c > file`).
    ///
    /// The output goes to a hidden temporary sibling, created exclusively, and
    /// is then renamed onto `outURL` without replacing anything. A failure, a
    /// cancel or a crash therefore leaves no partial file under the final name,
    /// and a file created there meanwhile is kept. `outURL` must not exist yet.
    ///
    /// - Parameters:
    ///   - archive: The local `.gz` file.
    ///   - outURL: The decompressed file to create.
    ///   - beforePublish: Optional hook that runs after `gunzip` succeeds and before
    ///     the rename; throwing from it aborts the operation.
    /// - Throws: ``ArchiveError`` if `outURL` already exists (also when created
    ///   meanwhile) or cannot be created, or if `gunzip` cannot be launched or
    ///   fails; `CancellationError` when the task is cancelled. Errors from closing
    ///   the temporary file and from `beforePublish` are rethrown.
    private static func extractGzip(_ archive: URL, to outURL: URL,
                                    beforePublish: (() throws -> Void)? = nil) async throws {
        let fileManager = FileManager.default
        guard (try? fileManager.attributesOfItem(atPath: outURL.path)) == nil else {
            throw ArchiveError(message: String(localized: "Destination file already exists: \(outURL.lastPathComponent)"))
        }
        let parent = outURL.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".sudocommander-archive-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else {
            throw ArchiveError(message: String(localized: "Could not create destination file: \(outURL.lastPathComponent)"))
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? output.close()
            try? fileManager.removeItem(at: temporary)   // already renamed away on success
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        proc.arguments = ["-c", archive.path]
        proc.standardOutput = output
        try await run(proc, verb: String(localized: "Extract"))
        try output.close()
        try beforePublish?()
        try Task.checkCancellation()
        // The file takes the Unicode form of the archive's own stored name.
        let name = POSIXFileSystem.name(outURL.lastPathComponent, like: POSIXFileSystem.storedName(of: archive))
        do {
            // Exclusive: a separate existence check plus rename could replace a
            // file created while gunzip was running.
            try POSIXFileSystem.rename(temporary, toParent: parent, name: name)
        } catch let error as POSIXFileSystemError where error.code == EEXIST {
            throw ArchiveError(message: String(localized: "Destination file already exists: \(outURL.lastPathComponent)"))
        } catch {
            throw ArchiveError(message: String(localized: "Could not create destination file: \(outURL.lastPathComponent)"))
        }
    }

    /// Returns the environment with the locale forced to `en_US.UTF-8` for the CLI tools.
    ///
    /// `tar -tv` formats its dates by locale (German: "5 März"), and
    /// `parseVerboseList` expects the English form ("Mar  5"). In a non-UTF-8
    /// locale tar also prints non-ASCII bytes of names as octal escapes.
    private static func utf8Env() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    /// Thread-safe holder that bridges Swift task cancellation to `Process`.
    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func register(_ process: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            self.process = process
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let process = process
            lock.unlock()
            process?.terminate()
        }

        var wasCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    /// Returns bsdtar's stderr without its noise.
    ///
    /// Drops the "tar: " prefix, the trailing "Error exit delayed from previous
    /// errors." line, the "Removing leading '/' from member names" notice and the
    /// meaningless errno suffixes bsdtar appends to a refused entry ("Unknown
    /// error: -1", "Undefined error: 0"). Translate only a complete known
    /// diagnostic so that any additional details remain available.
    static func cleanedToolOutput(_ raw: String) -> String {
        let detail = raw.split(separator: "\n", omittingEmptySubsequences: true)
            .map { line -> String in
                var text = String(line).trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("tar: ") { text.removeFirst(5) }
                for noise in [": Unknown error: -1", ": Undefined error: 0"] where text.hasSuffix(noise) {
                    text.removeLast(noise.count)
                }
                return text
            }
            .filter { !$0.isEmpty && $0 != "Error exit delayed from previous errors."
                && $0 != "Removing leading '/' from member names" }
            .joined(separator: "\n")
        if detail == "Error opening archive: Unrecognized archive format" {
            return String(localized: "Archive format not recognized. The file may be damaged or in an unsupported format.")
        }
        return detail
    }

    /// Runs `proc` off the main thread and collects its stderr.
    ///
    /// Cancelling the task terminates the child process.
    ///
    /// - Throws: ``ArchiveError`` if the process cannot be launched or exits with a
    ///   non-zero status (with the cleaned stderr); `CancellationError` when the task
    ///   is cancelled.
    private static func run(_ proc: Process, verb: String) async throws {
        let errPipe = Pipe()
        proc.standardError = errPipe
        // Redirect stdin to nowhere: a tool that asks for the password of an
        // encrypted archive gets EOF at once and aborts instead of waiting forever.
        proc.standardInput = FileHandle.nullDevice
        proc.environment = utf8Env()
        let box = ProcessBox()
        let result: (status: Int32, stderr: Data) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try proc.run()
                    } catch {
                        continuation.resume(throwing: ArchiveError(message:
                            String(localized: "\(verb) failed: \(error.localizedDescription)")))
                        return
                    }
                    // Register only after a successful launch: terminate() on a
                    // process that never launched raises an Objective-C exception
                    // Swift cannot catch (as in RemoteFileService.run). If the task
                    // was cancelled meanwhile, stop the child here; the drain and
                    // waitUntilExit() below still reap it.
                    if !box.register(proc) {
                        proc.terminate()
                    }
                    // stderr only feeds the error text: a failed read leaves it empty.
                    let errData = (try? errPipe.fileHandleForReading.readPipeToEnd()) ?? Data()
                    proc.waitUntilExit()
                    if box.wasCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: (proc.terminationStatus, errData))
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }

        guard result.status == 0 else {
            let stderr = Self.cleanedToolOutput(String(data: result.stderr, encoding: .utf8) ?? "")
            let detail = stderr.isEmpty ? String(localized: "Exit code \(result.status)") : stderr
            throw ArchiveError(message: String(localized: "\(verb) failed: \(detail)"))
        }
    }

    #if DEBUG
    /// Regression-test hook for the cancellation bridge.
    ///
    /// - Throws: ``ArchiveError`` if the process cannot be launched or exits with a
    ///   non-zero status; `CancellationError` when the task is cancelled.
    static func runCancellableProcessForTesting(_ process: Process) async throws {
        try await run(process, verb: "Test")
    }
    #endif
}

// MARK: - Child-process pipes

extension FileHandle {
    /// Reads a child process's pipe to its end with the throwing API.
    ///
    /// `readDataToEndOfFile()` raises an Objective-C exception on a read error,
    /// which no Swift `catch` stops. A failed read closes the handle, so a child
    /// still writing gets EPIPE instead of blocking on a full pipe — the caller's
    /// `waitUntilExit()` still returns.
    ///
    /// - Returns: Everything read; empty when the writer closed without output.
    /// - Throws: The read error.
    func readPipeToEnd() throws -> Data {
        do {
            return try readToEnd() ?? Data()
        } catch {
            try? close()
            throw error
        }
    }
}

// MARK: - Archive browsing engine (virtual FS, read-only)

/// An entry inside an archive, with its full internal path as `tar -tv` lists it.
///
/// Directory paths end with "/". `size` is nil for directories, symbolic links,
/// device nodes, single `.gz` files, hard links whose target is not in the
/// listing, and every entry of the name-only fallback. `modificationDate` is nil
/// for `.gz` files and in the name-only fallback.
struct ArchiveEntry: Hashable {
    let path: String
    let isDirectory: Bool
    var size: Int64?
    var modificationDate: Date?
    /// `true` when tar printed a year instead of a time ("Mar  5  2019").
    ///
    /// tar does so for dates more than half a year from now. `modificationDate`
    /// is then local midnight.
    var modificationDateIsDayOnly = false
    var isSymbolicLink = false
    /// Any execute bit in the mode string; decides the Finder kind of extensionless files.
    var isExecutable = false
}

extension ArchiveService {
    /// Resolves a selected virtual entry inside an operation-owned extraction.
    ///
    /// - Parameters:
    ///   - relativePath: The entry's path inside the archive; a trailing "/" is allowed.
    ///   - directory: The local folder the archive was extracted into.
    /// - Returns: The extracted file or folder, or `nil` if the path is absolute, contains
    ///   "." or ".." components, leads outside `directory` via a symlinked parent,
    ///   or does not exist.
    /// - Throws: The error from `FileManager.attributesOfItem(atPath:)` for any failure
    ///   other than a missing item.
    static func extractedItem(relativePath: String, in directory: URL) throws -> URL? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard directory.isFileURL, !relativePath.hasPrefix("/"), !components.isEmpty,
              !components.contains("."), !components.contains("..") else { return nil }
        let clean = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let from = root.appendingPathComponent(clean).standardizedFileURL
        // Resolve the parent only: the selected entry may itself be a dangling
        // link, but an intermediate link must not redirect a move outside staging.
        let parent = from.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard parent.path == root.path || parent.path.hasPrefix(root.path + "/") else { return nil }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: from.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return from
    }

    /// Lists all entries of an archive (flat, full internal path) with size and
    /// modification date.
    ///
    /// Missing intermediate directories are inferred by the panel when building
    /// the level. Runs `tar -tv` synchronously; unsafe names are dropped (see
    /// `sanitizedEntryPath(_:isDirectory:)`). Falls back to the name-only listing
    /// (`tar -t`, no sizes or dates) when a line does not have the expected shape.
    ///
    /// - Throws: ``ArchiveError`` if the URL is not local, the format is unsupported,
    ///   or `tar` cannot be launched or fails; `CancellationError` if the task is
    ///   cancelled before the name-only pass.
    static func listEntries(archive: URL) throws -> [ArchiveEntry] {
        guard archive.isFileURL else {
            throw ArchiveError(message: String(localized: "Archive operations require local file paths."))
        }
        guard let kind = kind(for: archive) else {
            throw ArchiveError(message: String(localized: "Unsupported archive format: \(archive.lastPathComponent)"))
        }
        switch kind {
        case .zip, .tar:
            // libarchive (`tar -tv`) for both families. Not `unzip -Z1` for ZIPs:
            // Apple's unzip prints every UTF-8 continuation byte in 0x80–0x9F as
            // "?", which mangles ß, €, CJK, Cyrillic and decomposed umlauts, and
            // copy-out would not find such entries. bsdtar prints the raw UTF-8
            // names and tolerates leading junk bytes (exit 0). The verbose listing
            // adds mode, size and modification date per entry (`parseVerboseList`).
            // No "--": in `tar -tvf <path>` the path is the argument of `-f` and
            // is taken literally (always absolute here); a "--" would be read as
            // a file name. `tolerateWarnings` keeps a listing that ends in exit 1.
            let verb = String(localized: "Read archive")
            let verbose = try capture("/usr/bin/tar", ["-tvf", archive.path], verb: verb, tolerateWarnings: true)
            if let entries = parseVerboseList(verbose) { return entries }
            // A line shape this parser does not know: fall back to the names only
            // rather than drop entries. The second pass reads the whole archive
            // again, and `capture` cannot be interrupted, so it does not start for
            // a listing nobody waits for any more.
            try Task.checkCancellation()
            let names = try capture("/usr/bin/tar", ["-tf", archive.path], verb: verb, tolerateWarnings: true)
            return parseNameList(names)
        case .gz:
            return [ArchiveEntry(path: gzipEntryName(of: archive), isDirectory: false, size: nil)]
        }
    }

    /// Runs `exe` with `args` synchronously and returns its stdout; stderr is discarded.
    ///
    /// With `tolerateWarnings`, exit status 1 also counts as success when stdout is
    /// not empty: a partial listing beats an error.
    ///
    /// - Throws: ``ArchiveError`` if the tool cannot be launched, reading its output
    ///   fails, or it exits with any other status.
    private static func capture(_ exe: String, _ args: [String], verb: String,
                                tolerateWarnings: Bool = false) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        // Route stdin to nowhere, as in `run`: a password prompt gets EOF at once
        // instead of blocking the read of stdout forever.
        proc.standardInput = FileHandle.nullDevice
        proc.environment = utf8Env()
        do {
            try proc.run()
        } catch {
            throw ArchiveError(message: String(localized: "\(verb) failed: \(error.localizedDescription)"))
        }
        // Drain stdout and stderr concurrently: otherwise the child can fill one
        // pipe while we block on the other, a deadlock.
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            _ = try? errPipe.fileHandleForReading.readPipeToEnd()
            group.leave()
        }
        let output = Result { try outPipe.fileHandleForReading.readPipeToEnd() }
        group.wait()
        proc.waitUntilExit()
        // A failed read is an error, not an empty listing — reported once the tool has ended.
        let outData: Data
        do {
            outData = try output.get()
        } catch {
            throw ArchiveError(message: String(localized: "\(verb) failed: \(error.localizedDescription)"))
        }
        let status = proc.terminationStatus
        // Exit ≥ 2, or exit 1 without output, stays an error (see the doc comment).
        let ok = status == 0 || (tolerateWarnings && status == 1 && !outData.isEmpty)
        guard ok else {
            throw ArchiveError(message: String(localized: "\(verb) failed (exit \(status))"))
        }
        // Decode robustly: a single non-UTF-8 byte in one name (e.g. a ZIP with
        // Latin-1 or CP437 names) would make `.utf8` return nil and the whole
        // list appear empty. Try clean UTF-8 first, otherwise decode lossily
        // (invalid bytes become U+FFFD), so all entries stay visible.
        if let clean = String(data: outData, encoding: .utf8) { return clean }
        return String(decoding: outData, as: UTF8.self)
    }

    // internal (not private) for unit tests of the sanitization.
    /// Parses a newline-separated archive name list (`tar -t`) into sanitized entries.
    ///
    /// Fallback without sizes and dates; the rules live in `sanitizedEntryPath(_:isDirectory:)`.
    static func parseNameList(_ text: String) -> [ArchiveEntry] {
        var result: [ArchiveEntry] = []
        for raw in listingLines(text) {
            guard let sanitized = sanitizedEntryPath(unescapeListingName(raw)) else { continue }
            result.append(ArchiveEntry(path: sanitized.path, isDirectory: sanitized.isDirectory, size: nil))
        }
        return result
    }

    /// Splits listing output on all line-ending variants.
    ///
    /// In Swift `"\r\n"` is one grapheme cluster, so `split(separator: "\n")` would
    /// not split CRLF lines, and a later `hasSuffix("\r")` would fail. Hence `\n`,
    /// `\r\n` and `\r` are explicit separators, and no trailing `\r` can stick to a path.
    private static func listingLines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: true,
                   whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
    }

    /// Sanitizes one entry name from an untrusted archive.
    ///
    /// Hardening: discards names that contain control characters (spoofing,
    /// problems with C APIs), are absolute (leading "/") or have a ".." component
    /// (escape from the archive root), and removes "." components. Such names must
    /// be neither displayed nor used for navigation or copy-out. A trailing "/" (or
    /// `isDirectory`) marks a directory, whose path then ends with "/".
    ///
    /// - Returns: The normalized path and the directory flag, or `nil` for a dropped or empty name.
    static func sanitizedEntryPath(_ name: String, isDirectory: Bool = false) -> (path: String, isDirectory: Bool)? {
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return nil }
        if name.hasPrefix("/") { return nil }
        let comps = name.split(separator: "/", omittingEmptySubsequences: true)
        if comps.contains("..") { return nil }
        let normalized = comps.filter { $0 != "." }.joined(separator: "/")
        guard !normalized.isEmpty else { return nil }
        let directory = isDirectory || name.hasSuffix("/")
        return (normalized + (directory ? "/" : ""), directory)
    }

    /// Reverses the escaping bsdtar applies to names in listings (`safe_fprintf`).
    ///
    /// A literal backslash arrives as `\\`, control characters as `\n`, `\t`, …
    /// (the sanitizer then drops the name), and bytes that are not printable in the
    /// UTF-8 locale as octal `\ooo`. Bytes that do not form valid UTF-8 become U+FFFD.
    /// Without the reversal, `back\slash.txt` would be listed as `back\\slash.txt`,
    /// and copy-out could not find the extracted file. ZIP extraction still turns a
    /// backslash into a folder separator.
    static func unescapeListingName(_ raw: Substring) -> String {
        guard raw.utf8.contains(0x5C) else { return String(raw) }   // no backslash: the common case
        let bytes = Array(raw.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == 0x5C, index + 1 < bytes.count else {
                result.append(byte)
                index += 1
                continue
            }
            let next = bytes[index + 1]
            if let control = controlEscapes[next] {
                result.append(control)
                index += 2
            } else if octalDigits.contains(next) {
                // "%03o": up to three octal digits.
                var value = 0
                var digits = 0
                while digits < 3, index + 1 + digits < bytes.count, octalDigits.contains(bytes[index + 1 + digits]) {
                    value = value * 8 + Int(bytes[index + 1 + digits] - 0x30)
                    digits += 1
                }
                result.append(UInt8(truncatingIfNeeded: value))
                index += 1 + digits
            } else {
                // Not an escape bsdtar produces: keep the backslash literally.
                result.append(byte)
                index += 1
            }
        }
        // Lossy on purpose: a name with bytes that are not UTF-8 stays visible (as U+FFFD)
        // instead of vanishing from the listing.
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: result, as: UTF8.self)
    }

    /// bsdtar's escape letters (`bsdtar_expand_char`): "\\" and the C control escapes.
    private static let controlEscapes: [UInt8: UInt8] = [
        UInt8(ascii: "\\"): 0x5C, UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08,
        UInt8(ascii: "f"): 0x0C, UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D,
        UInt8(ascii: "t"): 0x09, UInt8(ascii: "v"): 0x0B
    ]
    private static let octalDigits: ClosedRange<UInt8> = 0x30...0x37

    /// Parses `tar -tv` output into entries with size, modification date and kind flags.
    ///
    /// bsdtar prints one entry per line in `ls -l` style (`list_item_verbose`):
    ///
    ///     -rw-r--r--  0 user   staff    4321 Mar  3 12:00 agenda.md
    ///     drwxr-xr-x  0 501    0           0 Jan  5  2024 photos/
    ///     lrwxr-xr-x  0 user   staff       0 Mar  3 12:00 link -> agenda.md
    ///     hrw-r--r--  0 user   staff       0 Mar  3 12:00 copy.md link to agenda.md
    ///
    /// The name is everything after the time field and may contain spaces, " -> "
    /// or anything else; the metadata is located from the left at the first run
    /// `size month day time|year` (user and group names may contain spaces too).
    /// Entries within half a year of now carry a time but no year (inferred as the
    /// closest year), older ones a year but no time (`modificationDateIsDayOnly`).
    /// Symbolic links lose their " -> target" suffix, hard links their
    /// " link to target" suffix and take the target's size — split at the first
    /// occurrence, which only misreads link names that contain the separator
    /// themselves. Names are unescaped and sanitized like the name list.
    ///
    /// - Parameters:
    ///   - text: The complete stdout of `tar -tv`.
    ///   - now: Reference date for the year of time-only entries (tar's own "now").
    /// - Returns: The entries, or `nil` if any line does not have the expected shape
    ///   (the caller then falls back to the name list).
    static func parseVerboseList(_ text: String, now: Date = Date()) -> [ArchiveEntry]? {
        var result: [ArchiveEntry] = []
        var sizes: [String: Int64] = [:]                 // path → size, resolves hard links
        var hardLinks: [(index: Int, target: String)] = []
        // tar formats with `localtime` in the same environment; one calendar for all lines.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        for line in listingLines(text) {
            guard let fields = VerboseFields(line: line) else { return nil }
            var rawName = fields.name
            var linkTarget: Substring?
            switch fields.typeCharacter {
            case "l": rawName = splitLinkSuffix(rawName, separator: " -> ").name
            case "h": (rawName, linkTarget) = splitLinkSuffix(rawName, separator: " link to ")
            default: break
            }
            guard let sanitized = sanitizedEntryPath(unescapeListingName(rawName),
                                                     isDirectory: fields.typeCharacter == "d") else { continue }
            let isSymbolicLink = fields.typeCharacter == "l"
            let hasOwnSize = !sanitized.isDirectory && !isSymbolicLink && fields.typeCharacter != "h"
            var entry = ArchiveEntry(path: sanitized.path, isDirectory: sanitized.isDirectory,
                                     size: hasOwnSize ? fields.size : nil)
            (entry.modificationDate, entry.modificationDateIsDayOnly) = fields.modificationDate(now: now, calendar: calendar)
            entry.isSymbolicLink = isSymbolicLink
            entry.isExecutable = fields.isExecutable
            if let size = entry.size { sizes[entry.path] = size }
            if let linkTarget, let target = sanitizedEntryPath(unescapeListingName(linkTarget)) {
                hardLinks.append((result.count, target.path))
            }
            result.append(entry)
        }
        for link in hardLinks {
            guard let size = sizes[link.target] else { continue }
            result[link.index].size = size
            sizes[result[link.index].path] = size          // a link to this link resolves too
        }
        return result
    }

    /// Splits "name<separator>target" at the first occurrence of `separator`.
    private static func splitLinkSuffix(_ raw: Substring, separator: String) -> (name: Substring, target: Substring?) {
        guard let range = raw.range(of: separator) else { return (raw, nil) }
        return (raw[..<range.lowerBound], raw[range.upperBound...])
    }

    /// The size column of a `tar -tv` line: bytes, or "major,minor" for device nodes.
    private enum VerboseSizeField { case bytes(Int64), device }
    /// The last date column of a `tar -tv` line: a time within half a year of now, a year otherwise.
    private enum VerboseStamp { case time(hour: Int, minute: Int), year(Int) }

    /// The fields of one `tar -tv` line; `name` is the raw (still escaped) remainder.
    private struct VerboseFields {
        let typeCharacter: Character
        let isExecutable: Bool
        /// nil for character and block devices, which print "major,minor" instead.
        let size: Int64?
        let month: Int
        let day: Int
        let stamp: VerboseStamp
        let name: Substring

        init?(line: Substring) {
            // Tokens separated by runs of spaces — tar pads with spaces only. Split on
            // bytes, not Characters: a name may begin with a combining mark, which would
            // otherwise glue the separating space to it.
            let utf8 = line.utf8
            var tokens: [Substring] = []
            var cursor = utf8.startIndex
            while cursor < utf8.endIndex {
                if utf8[cursor] == 0x20 {
                    cursor = utf8.index(after: cursor)
                    continue
                }
                var end = cursor
                while end < utf8.endIndex, utf8[end] != 0x20 { end = utf8.index(after: end) }
                tokens.append(line[cursor..<end])
                cursor = end
            }
            // mode nlink user group size month day time|year name… — the leftmost run
            // that reads as `size month day time|year` and still leaves a name behind it.
            guard tokens.count >= 9, tokens[0].count >= 10, Self.isDigits(tokens[1]),
                  let anchor = (4..<(tokens.count - 4)).first(where: { index in
                      Self.sizeField(tokens[index]) != nil && Self.monthNumber(tokens[index + 1]) != nil
                          && Self.dayNumber(tokens[index + 2]) != nil && Self.stamp(tokens[index + 3]) != nil
                  }),
                  let month = Self.monthNumber(tokens[anchor + 1]), let day = Self.dayNumber(tokens[anchor + 2]),
                  let stamp = Self.stamp(tokens[anchor + 3]) else { return nil }
            let mode = Array(tokens[0])
            typeCharacter = mode[0]
            isExecutable = [3, 6, 9].contains { "xst".contains(mode[$0]) }
            if case .bytes(let bytes)? = Self.sizeField(tokens[anchor]) { size = bytes } else { size = nil }
            self.month = month
            self.day = day
            self.stamp = stamp
            // The name follows the time field after exactly one space (tar prints " %s " + name).
            name = line[utf8.index(after: tokens[anchor + 3].endIndex)...]
        }

        /// The entry's modification date in `calendar` (Gregorian, local time zone — the
        /// frame tar formats in) and whether only the day is known.
        func modificationDate(now: Date, calendar: Calendar) -> (Date?, Bool) {
            var components = DateComponents(month: month, day: day)
            switch stamp {
            case .year(let year):
                components.year = year
                return (calendar.date(from: components), true)
            case .time(let hour, let minute):
                components.hour = hour
                components.minute = minute
                // tar prints a time (and no year) only within half a year of now, so
                // the matching year is the one that brings the date closest to now.
                let currentYear = calendar.component(.year, from: now)
                let candidates = (currentYear - 1...currentYear + 1).compactMap { year -> Date? in
                    components.year = year
                    return calendar.date(from: components)
                }
                let closest = candidates.min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
                return (closest, false)
            }
        }

        private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

        private static func isDigits(_ token: Substring) -> Bool {
            !token.isEmpty && token.utf8.allSatisfy { (0x30...0x39).contains($0) }
        }

        private static func sizeField(_ token: Substring) -> VerboseSizeField? {
            if isDigits(token), let bytes = Int64(token) { return .bytes(bytes) }
            let parts = token.split(separator: ",")
            if parts.count == 2, parts.allSatisfy({ isDigits($0) }) { return .device }
            return nil
        }

        private static func monthNumber(_ token: Substring) -> Int? {
            guard token.utf8.count == 3, let index = months.firstIndex(of: token.lowercased()) else { return nil }
            return index + 1
        }

        private static func dayNumber(_ token: Substring) -> Int? {
            guard isDigits(token), token.utf8.count <= 2, let day = Int(token), (1...31).contains(day) else { return nil }
            return day
        }

        private static func stamp(_ token: Substring) -> VerboseStamp? {
            if let colon = token.firstIndex(of: ":") {
                let hours = token[..<colon]
                let minutes = token[token.index(after: colon)...]
                guard isDigits(hours), hours.utf8.count <= 2, isDigits(minutes), minutes.utf8.count == 2,
                      let hour = Int(hours), let minute = Int(minutes), hour < 24, minute < 60 else { return nil }
                return .time(hour: hour, minute: minute)
            }
            // `%Y` prints the year without padding: four digits normally, fewer or five for broken stamps.
            guard isDigits(token), token.utf8.count <= 5, let year = Int(token) else { return nil }
            return .year(year)
        }
    }
}
