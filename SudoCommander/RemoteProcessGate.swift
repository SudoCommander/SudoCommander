import Foundation

/// A user stopped a batch after the server had already confirmed at least one move.
struct InterruptedRemoteMove: LocalizedError {
    let completed: Int
    let total: Int
    var errorDescription: String? { String(localized: "Move cancelled. The server confirmed \(completed) of \(total) moves.") }

    static func stopping(completed: Int, total: Int) -> Error {
        completed == 0 ? CancellationError() : InterruptedRemoteMove(completed: completed, total: total)
    }
}

/// The local child was started, but the server's change was not acknowledged.
struct UnconfirmedRemoteChange: LocalizedError {
    let paths: [String]
    var errorDescription: String? {
        let list = paths.joined(separator: "\n")
        return String(localized: "The server did not confirm the change. Check these paths before retrying:\n\(list)")
    }

    /// A normal zero exit is an acknowledgement. Never infer success from a signal
    /// or missing reply, or infer that an interrupted remote command did nothing.
    static func checkExit(paths: [String], cancelled: Bool, status: Int32, normalExit: Bool = true) throws {
        if paths.isEmpty {
            if cancelled { throw CancellationError() }
            return
        }
        // SSH reserves 255 for errors including a lost connection. It cannot
        // tell us whether the remote command got as far as changing the path.
        if !normalExit || status == 255 || (cancelled && status != 0) { throw UnconfirmedRemoteChange(paths: paths) }
    }
}

/// Orders cancellation against starting an SSH/SCP child or writing the first
/// bytes of an SFTP mutation. No pipe wait or process exit wait holds the lock.
final class RemoteProcessGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var interruptibleChild: Process?

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Performs a short admission step only if cancellation has not won.
    func whileActive<T>(_ work: () throws -> T) throws -> T {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            return try work()
        }
    }

    /// Only successfully launched interruptible children are eligible for termination.
    /// An SFTP child owns its bounded shutdown while it awaits protocol replies.
    func launch(_ process: Process, interruptOnCancel: Bool) throws {
        try whileActive {
            try process.run()
            if interruptOnCancel { interruptibleChild = process }
        }
    }

    func cancel() {
        let child: Process? = lock.withLock {
            cancelled = true
            defer { interruptibleChild = nil }
            return interruptibleChild
        }
        if let child, child.isRunning { child.terminate() }
    }
}
