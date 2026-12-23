// Reports changes to the entries of one local folder (ADR 0018).
import Foundation

/// Watches one folder with a kqueue-backed `DispatchSource` and reports a
/// change once per burst.
///
/// The vnode source fires for every entry that is added, removed or renamed
/// (and when the folder itself goes away); a copy of 200 files fires 200
/// times. Events are coalesced: the callback runs `debounce` seconds after
/// the last event. Reading the folder is the caller's job.
final class DirectoryWatcher {
    /// Device and inode of a directory: a folder renamed away and recreated at
    /// the same path is a different directory.
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    /// An open event-only descriptor of a folder, not yet watched.
    struct Handle: Sendable {
        let descriptor: Int32
        let identity: Identity

        /// Opens `url` for event notifications; `nil` when it cannot be opened.
        ///
        /// Blocks for as long as the file system does — on an unresponsive
        /// network volume indefinitely. Never call it on the main thread.
        static func open(_ url: URL) -> Handle? {
            let descriptor = url.path.withCString { Darwin.open($0, O_EVTONLY) }
            guard descriptor >= 0 else { return nil }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                Darwin.close(descriptor)
                return nil
            }
            return Handle(descriptor: descriptor, identity: Identity(device: info.st_dev, inode: info.st_ino))
        }

        /// Closes a handle that will not become a watcher.
        func close() { Darwin.close(descriptor) }
    }

    /// What arming a watcher for a folder needs, worked out off the main thread.
    enum Preparation: Sendable {
        /// The existing watcher still watches the folder.
        case keep
        /// The folder is open and ready to be watched.
        case opened(Handle)
        /// The folder cannot be opened.
        case unavailable
    }

    let url: URL
    let identity: Identity
    private let source: DispatchSourceFileSystemObject
    private let queue: DispatchQueue
    private let debounce: TimeInterval
    private var pending: DispatchWorkItem?

    /// Watches the folder `handle` was opened for.
    ///
    /// The watcher owns and closes the descriptor. `onChange` runs on `queue`.
    init(url: URL, handle: Handle, debounce: TimeInterval = 0.5, queue: DispatchQueue = .main,
         onChange: @escaping () -> Void) {
        identity = handle.identity
        self.url = url
        self.queue = queue
        self.debounce = debounce
        let descriptor = handle.descriptor
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: queue)
        source.setCancelHandler { Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in self?.schedule(onChange) }
        source.resume()
    }

    /// Opens and watches `url` on the calling thread; `nil` when the folder cannot be opened.
    ///
    /// Opening blocks on an unresponsive volume, so the panels use ``prepare(_:keeping:)`` instead.
    convenience init?(url: URL, debounce: TimeInterval = 0.5, queue: DispatchQueue = .main,
                      onChange: @escaping () -> Void) {
        guard let handle = Handle.open(url) else { return nil }
        self.init(url: url, handle: handle, debounce: debounce, queue: queue, onChange: onChange)
    }

    /// Does the blocking part of arming on a background queue.
    ///
    /// `open` and `stat` block while a network volume does not answer. On the main
    /// thread they would freeze the whole app, at launch too. Here only
    /// the awaiting load waits, and the panel stays usable.
    ///
    /// - Parameters:
    ///   - url: The folder to watch.
    ///   - identity: The identity the current watcher of `url` watches, if any.
    /// - Returns: `.keep` when that directory is still at `url`, otherwise the
    ///   opened folder or `.unavailable`.
    static func prepare(_ url: URL, keeping identity: Identity?) async -> Preparation {
        await withCheckedContinuation { continuation in
            // GCD, not the cooperative pool: a thread stuck in `open` must not
            // take one of the few threads Swift concurrency runs on.
            DispatchQueue.global(qos: .utility).async {
                if let identity, Self.identity(at: url) == identity {
                    continuation.resume(returning: .keep)
                } else {
                    continuation.resume(returning: Handle.open(url).map(Preparation.opened) ?? .unavailable)
                }
            }
        }
    }

    /// The identity of the directory at `url` now; `nil` if there is none.
    ///
    /// Blocks like ``Handle/open(_:)``.
    static func identity(at url: URL) -> Identity? {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ $0.map { stat($0, &info) } }) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    deinit {
        cancel()
    }

    /// Stops watching; a pending callback is dropped.
    func cancel() {
        pending?.cancel()
        pending = nil
        if !source.isCancelled { source.cancel() }
    }

    private func schedule(_ onChange: @escaping () -> Void) {
        pending?.cancel()
        let work = DispatchWorkItem(block: onChange)
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}
