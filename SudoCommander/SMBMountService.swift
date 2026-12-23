import Foundation
import AppKit

/// A mount or unmount failure with a localized, user-facing message.
struct SMBMountError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Has macOS mount SMB shares and returns their local `/Volumes/…` path; also ejects volumes.
///
/// There is deliberately no SMB protocol code and no password handling of our
/// own: `NSWorkspace` hands the `smb://` URL to macOS, which shows its login
/// dialog and mounts the volume. Afterwards the share is an ordinary local path.
/// An already mounted share is found without mounting it again.
@MainActor
final class SMBMountService {
    /// The shared instance used by the app.
    static let shared = SMBMountService()

    private let resourceKeys: [URLResourceKey] = [
        .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeURLForRemountingKey, .volumeNameKey
    ]

    /// Returns all currently mounted network volumes.
    ///
    /// Used to match mount requests. Hidden volumes are skipped.
    ///
    /// - Returns: The mount URLs, or an empty list if the volumes cannot be enumerated.
    func networkVolumeURLs() -> [URL] {
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: resourceKeys, options: [.skipHiddenVolumes]) else {
            return []
        }
        return urls.filter { isNetworkVolume($0) }
    }

    private func isNetworkVolume(_ url: URL) -> Bool {
        let v = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsBrowsableKey])
        return (v?.volumeIsLocal == false) && (v?.volumeIsBrowsable != false)
    }

    /// Finds an already-mounted volume for the requested `smb://` URL.
    ///
    /// A volume with a remount URL matches by host and share. For a host-only URL
    /// the first volume of that host matches. A volume without a remount URL (e.g.
    /// a third-party mount) matches a share by its volume name alone.
    ///
    /// Known limits: the name-only match can return another server's
    /// share of the same name, and a host-only URL never lets the user pick a
    /// second share of a host that is already mounted.
    ///
    /// - Returns: The local mount URL, or `nil` if no mounted volume matches.
    func mountedVolume(for smbURL: URL) -> URL? {
        let wantHost = smbURL.host?.lowercased()
        let wantShare = firstPathComponent(smbURL.path)?.lowercased()
        for vol in networkVolumeURLs() {
            let vals = try? vol.resourceValues(forKeys: [.volumeURLForRemountingKey, .volumeNameKey])
            if let remount = vals?.volumeURLForRemounting {
                guard remount.host?.lowercased() == wantHost else { continue }
                if let wantShare {
                    if firstPathComponent(remount.path)?.lowercased() == wantShare { return vol }
                } else {
                    return vol   // Host-only: first volume of this host
                }
            } else if let wantShare {
                // No remount URL: match by volume name or mount folder, so an
                // already mounted share is not mounted again. The host is not
                // checked here.
                let volName = (vals?.volumeName ?? vol.lastPathComponent).lowercased()
                if volName == wantShare { return vol }
            }
            // A host-only request cannot be matched without a remount URL: skip.
        }
        return nil
    }

    /// Mounts an SMB share if needed and returns its local mount path.
    ///
    /// An already mounted share returns at once (see `mountedVolume(for:)`).
    /// Otherwise `NSWorkspace.open` hands the URL to macOS, which asks for the login
    /// and mounts the share, and the call waits for the new network volume. The
    /// timeout is generous because the user is typing in the system dialog.
    ///
    /// - Parameters:
    ///   - smbURL: The `smb://` address. Without a share path, a mounted share of that
    ///     host is returned if there is one; otherwise the share the user picks in the
    ///     macOS dialog.
    ///   - timeout: Seconds to wait for the volume to appear after handing the URL to macOS.
    /// - Returns: The local `/Volumes/…` URL of the mounted share.
    /// - Throws: ``SMBMountError`` if macOS cannot open the URL or no matching volume appears
    ///   before `timeout`; `CancellationError` if the task is cancelled while waiting.
    func mountOrFind(_ smbURL: URL, timeout: TimeInterval = 120) async throws -> URL {
        if let existing = mountedVolume(for: smbURL) {
            return Self.resolveSubpath(on: existing, for: smbURL)
        }

        // Host only (no share): macOS shows a share picker, and the only newly
        // added network volume is the one the user chose. With a share, the
        // polling goes through mountedVolume(for:) instead, so an unrelated new
        // mount (Time Machine, auto-reconnect) is not picked up; a volume without
        // a remount URL still matches by name alone.
        let hostOnly = firstPathComponent(smbURL.path) == nil
        let before = hostOnly ? Set(networkVolumeURLs().map(\.path)) : []
        guard NSWorkspace.shared.open(smbURL) else {
            throw SMBMountError(message: String(localized: "Could not open “\(smbURL.absoluteString)”."))
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 400_000_000)   // 0.4 s
            if let v = mountedVolume(for: smbURL) { return Self.resolveSubpath(on: v, for: smbURL) }
            if hostOnly, let v = networkVolumeURLs().first(where: { !before.contains($0.path) }) {
                return v
            }
        }
        throw SMBMountError(message: String(localized:
            "Timed out connecting to “\(smbURL.host ?? smbURL.absoluteString)” (cancelled or sign-in not completed)."))
    }

    /// Appends any subfolder components beyond the share name in `smbURL` to the mounted `volumeURL`.
    ///
    /// For `smb://nas/share/projects/2026` mounted at `/Volumes/share`, this returns
    /// `/Volumes/share/projects/2026` when that folder exists on the mount (falling back
    /// to `volumeURL` if absent). Dot-dot segments and links that resolve outside the share are rejected.
    nonisolated static func resolveSubpath(on volumeURL: URL, for smbURL: URL,
                                           isDirectory: (URL) -> Bool = { url in
                                               var directory: ObjCBool = false
                                               return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                                                   && directory.boolValue
                                           }) -> URL {
        let components = smbURL.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.count > 1 else { return volumeURL }
        let subcomponents = components.dropFirst()
        guard !subcomponents.contains(".."), !subcomponents.contains(".") else { return volumeURL }
        var target = volumeURL
        for part in subcomponents {
            target.appendPathComponent(part)
        }
        guard isDirectory(target) else { return volumeURL }
        let root = volumeURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let resolved = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard resolved.starts(with: root) else { return volumeURL }
        // Do not hand back a link that might point elsewhere when the panel opens it.
        return resolved.dropFirst(root.count).reduce(volumeURL) { $0.appendingPathComponent($1) }
    }

    /// Unmounts a volume (eject); reversible, no data loss.
    ///
    /// Not SMB-specific: external drives go through here too. `ejectDisk: true`
    /// also ejects all partitions of the physical disk, as the Finder does, so
    /// the drive can be unplugged safely. `.withoutUI` suppresses the system's
    /// "Volume in use" dialog, which on macOS 15 and later can stay invisible
    /// and look like a hang; a busy volume returns an error instead. After
    /// 25 seconds the call gives up, even if the system call has not returned.
    ///
    /// - Parameters:
    ///   - volumeURL: The mount point of the volume.
    ///   - ejectDisk: `true` to also eject all partitions of the physical disk.
    /// - Throws: ``SMBMountError`` in every failure case: after the timeout, or
    ///   wrapping the error of `FileManager.unmountVolume(at:options:)`
    ///   (e.g. volume busy, or cancellation).
    func unmount(_ volumeURL: URL, ejectDisk: Bool = false) async throws {
        let options: FileManager.UnmountOptions = ejectDisk
            ? [.allPartitionsAndEjectDisk, .withoutUI]
            : [.withoutUI]
        let timeoutError = SMBMountError(message: String(localized:
            "Ejecting is taking unusually long – the drive may still be in use. Please close any open files/apps and try again."))
        do {
            try await Self.withTimeout(.seconds(25), timeoutError: timeoutError) {
                try await FileManager.default.unmountVolume(at: volumeURL, options: options)
            }
        } catch let smb as SMBMountError {
            throw smb
        } catch {
            throw SMBMountError(message: String(localized:
                "Unable to eject – files or apps may still be open on the drive. (\(error.localizedDescription))"))
        }
    }

    /// Runs `operation` and stops waiting for it after `timeout`, even if it ignores cancellation.
    ///
    /// A task group cannot bound the wait: it awaits all of its children, so
    /// an unmount that ignores cancellation held the group until the system
    /// call returned. Here the first of result, timeout and cancellation
    /// resumes the caller. The operation is then cancelled and may finish in
    /// the background.
    ///
    /// - Parameters:
    ///   - timeout: How long to wait for `operation`.
    ///   - timeoutError: The error thrown when the time is up.
    ///   - operation: The work to run.
    /// - Throws: `timeoutError` after `timeout`, `CancellationError` if the
    ///   calling task is cancelled first, otherwise the error of `operation`.
    nonisolated static func withTimeout(
        _ timeout: Duration, timeoutError: Error,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let race = TimeoutRace()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard race.start(continuation) else { return }
                race.attach(Task {
                    do {
                        try await operation()
                        race.finish(.success(()))
                    } catch {
                        race.finish(.failure(error))
                    }
                })
                race.attach(Task {
                    try? await Task.sleep(for: timeout)
                    race.finish(.failure(timeoutError))
                })
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    private func firstPathComponent(_ path: String) -> String? {
        path.split(separator: "/", omittingEmptySubsequences: true).first.map(String.init)
    }
}

/// Resumes the caller of `SMBMountService.withTimeout` exactly once.
///
/// The first of result, timeout and cancellation wins and cancels the tasks
/// that are still running. A cancellation that arrives before the caller
/// waits is kept and delivered by `start(_:)`.
private final class TimeoutRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var early: Result<Void, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var isFinished = false

    /// Installs the waiting caller; returns `false` if the race is already over.
    func start(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        guard let early else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
        lock.unlock()
        continuation.resume(with: early)
        return false
    }

    /// Keeps `task` for cancellation; cancels it at once if the race is over.
    func attach(_ task: Task<Void, Never>) {
        lock.lock()
        let isOver = isFinished
        if !isOver { tasks.append(task) }
        lock.unlock()
        if isOver { task.cancel() }
    }

    /// Delivers the first result; later calls are ignored.
    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let waiting = continuation
        continuation = nil
        if waiting == nil { early = result }
        let running = tasks
        tasks = []
        lock.unlock()
        waiting?.resume(with: result)
        running.forEach { $0.cancel() }
    }
}
