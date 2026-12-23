import Foundation
import Darwin

/// Performs exact-path SFTP mutations by speaking the SFTP v3 protocol to a subsystem process.
///
/// Unlike shell `mv`/`ln`, a destination folder is never interpreted as an implicit container.
/// A lost reply is not evidence of failure: callers must retain recovery data.
enum SFTPRename {
    /// The result of an SFTP mutation, distinguishing a definite failure from an unknown outcome.
    enum Outcome: Equatable, Sendable {
        /// The server acknowledged every request with status `SSH_FX_OK`.
        case committed
        /// The server answered a request with a non-zero status code and its message.
        case rejected(code: UInt32, detail: String)
        /// No request was written; the remote side is unchanged by this call.
        case notSent(String)
        /// A request was dispatched but no authoritative reply arrived; it may or may not have taken effect.
        case uncertain(String)
    }

    private struct ProtocolError: Error {
        let detail: String
    }

    /// A single SFTP mutation request on exact paths.
    ///
    /// `replace` uses the `posix-rename@openssh.com` extension (atomic overwrite), `hardlink`
    /// uses `hardlink@openssh.com`. `rename`, `remove`, `mkdir` and `permissions` map to the core
    /// v3 `RENAME`, `REMOVE`, `MKDIR` and `SETSTAT` requests.
    enum Request: Sendable {
        case replace(String, String), hardlink(String, String)
        /// Core SFTP v3 rename: fails when the target exists (never clobbers).
        case rename(String, String)
        case remove(String), mkdir(String, UInt32), permissions(String, UInt32)

        /// All paths the request sends to the server.
        var paths: [String] {
            switch self {
            case .replace(let source, let target), .hardlink(let source, let target),
                 .rename(let source, let target): return [source, target]
            case .remove(let path), .mkdir(let path, _), .permissions(let path, _): return [path]
            }
        }

        /// The OpenSSH protocol extension the server must advertise, or `nil` for core SFTP v3 requests.
        var requiredExtension: String? {
            switch self {
            case .replace: return "posix-rename@openssh.com"
            case .hardlink: return "hardlink@openssh.com"
            default: return nil
            }
        }

        /// Encodes the request as an SFTP packet payload.
        ///
        /// - Parameter id: The request ID the server echoes in its STATUS reply.
        /// - Returns: The packet type, request ID and fields, without the 4-byte length prefix.
        func packet(id: UInt32) -> Data {
            let requestID = SFTPRename.uint32(id)
            switch self {
            case .replace(let source, let target), .hardlink(let source, let target):
                return Data([200]) + requestID + SFTPRename.string(requiredExtension!)
                    + SFTPRename.string(source) + SFTPRename.string(target)
            case .rename(let source, let target):
                return Data([18]) + requestID + SFTPRename.string(source) + SFTPRename.string(target)
            case .remove(let path):
                return Data([13]) + requestID + SFTPRename.string(path)
            case .mkdir(let path, let mode), .permissions(let path, let mode):
                let opcode: UInt8
                if case .mkdir = self { opcode = 14 } else { opcode = 9 }
                return Data([opcode]) + requestID + SFTPRename.string(path)
                    + SFTPRename.uint32(4) + SFTPRename.uint32(mode) // ATTR_PERMISSIONS
            }
        }
    }

    /// Publishes a remote file at an exact path, either by atomic rename over the target or by a no-clobber hard link.
    ///
    /// With a hard link, `source` stays in place; the caller removes it.
    /// Cancellation can stop negotiation or an unsent request. Once any mutation bytes
    /// have been dispatched it waits for an authoritative STATUS reply or reports uncertainty.
    /// The deadline bounds even a server whose SSH keepalive still responds.
    ///
    /// - Parameters:
    ///   - executable: The program that provides the SFTP subsystem on stdin/stdout (usually `ssh`).
    ///   - arguments: The arguments for `executable`.
    ///   - source: The remote source path.
    ///   - destination: The exact remote target path.
    ///   - replacing: `true` uses `posix-rename@openssh.com` to overwrite `destination`; `false`
    ///     creates `destination` as a hard link to `source`, which fails if the target exists.
    ///   - timeout: The overall deadline in seconds, including protocol negotiation (0 < timeout ≤ 300).
    /// - Returns: The outcome; `.notSent` for invalid input or failures before the request was written.
    static func perform(executable: String, arguments: [String], source: String, destination: String,
                        replacing: Bool, timeout: TimeInterval = 30) async -> Outcome {
        let request: Request = replacing ? .replace(source, destination) : .hardlink(source, destination)
        return await perform(executable: executable, arguments: arguments, requests: [request], timeout: timeout)
    }

    /// Sends a batch of SFTP requests in order over one connection and stops at the first non-success reply.
    ///
    /// A batch is recoverable, not atomic.
    /// Cancellation takes effect before the first dispatched byte and between requests;
    /// a request in flight always gets its bounded wait for a reply.
    /// After a rejection or an uncertain outcome, earlier requests of the batch may already have taken effect.
    ///
    /// - Parameters:
    ///   - executable: The program that provides the SFTP subsystem on stdin/stdout (usually `ssh`).
    ///   - arguments: The arguments for `executable`.
    ///   - requests: The requests to send; must not be empty and paths must not contain NUL bytes.
    ///   - timeout: The deadline in seconds per request (0 < timeout ≤ 300); a single request shares
    ///     it with protocol negotiation.
    /// - Returns: `.committed` if every request succeeded, otherwise the outcome of the first failing
    ///   step; `.notSent` for invalid input or failures before the first request was written.
    static func perform(executable: String, arguments: [String], requests: [Request], timeout: TimeInterval = 30) async -> Outcome {
        guard !requests.isEmpty, requests.count < Int(UInt32.max),
              requests.flatMap(\.paths).allSatisfy({ !$0.utf8.contains(0) && $0.utf8.count < 131_072 }),
              timeout.isFinite, timeout > 0, timeout <= 300 else {
            return .notSent(String(localized: "Invalid SFTP path"))
        }
        let cancellation = RemoteProcessGate()
        return await withTaskCancellationHandler {
            await Task.detached {
                exchange(executable: executable, arguments: arguments, requests: requests, timeout: timeout, cancellation: cancellation)
            }.value
        } onCancel: { cancellation.cancel() }
    }

    private static func exchange(executable: String, arguments: [String], requests: [Request],
                                 timeout: TimeInterval, cancellation: RemoteProcessGate) -> Outcome {
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        // Protocol STATUS is authoritative. Never wait on a stderr drain:
        // SSH helpers/descendants can retain that pipe after the child exits.
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var sent = false
        do {
            try cancellation.launch(process, interruptOnCancel: false)
            defer {
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                if process.isRunning { process.terminate() }
                if exited.wait(timeout: .now() + 0.1) == .timedOut, process.isRunning {
                    // Only the dedicated child, never a shared process group.
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 0.5)
                }
            }
            let writer = input.fileHandleForWriting.fileDescriptor
            let reader = output.fileHandleForReading.fileDescriptor
            try makeNonblocking(writer)
            try makeNonblocking(reader)
            guard fcntl(writer, F_SETNOSIGPIPE, 1) != -1 else { throw posixError() }

            try negotiate(reader: reader, writer: writer, deadline: deadline,
                          required: Set(requests.compactMap(\.requiredExtension)), cancellation: cancellation)
            for (index, request) in requests.enumerated() {
                let requestID = UInt32(index + 1)
                let requestDeadline = requests.count == 1 ? deadline : ProcessInfo.processInfo.systemUptime + timeout
                try writeFrame(request.packet(id: requestID), to: writer, deadline: requestDeadline,
                               cancellation: cancellation) { sent = true }
                let outcome = try parseStatus(readFrame(from: reader, deadline: requestDeadline), requestID: requestID)
                guard outcome == .committed else { return outcome }
            }
            return .committed
        } catch is CancellationError {
            let detail = String(localized: "Folder publication cancelled")
            return sent ? .uncertain(detail) : .notSent(detail)
        } catch {
            let detail = (error as? ProtocolError)?.detail ?? error.localizedDescription
            return sent ? .uncertain(detail) : .notSent(detail)
        }
    }

    private static func negotiate(reader: Int32, writer: Int32, deadline: TimeInterval, required: Set<String>,
                                  cancellation: RemoteProcessGate) throws {
        try writeFrame(Data([1]) + uint32(3), to: writer, deadline: deadline, cancellation: cancellation)
        var version = Reader(data: try readFrame(from: reader, deadline: deadline, cancellation: cancellation))
        guard try version.byte() == 2, try version.number() == 3 else {
            throw ProtocolError(detail: String(localized: "Unsupported SFTP version"))
        }
        var supported: Set<Data> = []
        while !version.isAtEnd {
            let name = try version.bytes(), value = try version.bytes()
            if value == Data("1".utf8) { supported.insert(name) }
        }
        if let extensionName = required.sorted().first(where: { !supported.contains(Data($0.utf8)) }) {
            throw ProtocolError(detail:
                String(localized: "Server does not support the required atomic SFTP operation: \(extensionName)"))
        }
    }

    /// Parses an SFTP STATUS reply for the given request.
    ///
    /// - Parameters:
    ///   - data: The reply payload without the 4-byte length prefix.
    ///   - requestID: The ID of the request the reply must answer.
    /// - Returns: `.committed` for status code 0, otherwise `.rejected` with the code and message.
    /// - Throws: A private protocol error if the reply is not a STATUS packet, carries a different
    ///   request ID, is truncated, contains invalid UTF-8, or has trailing data.
    static func parseStatus(_ data: Data, requestID: UInt32 = 1) throws -> Outcome {
        var reader = Reader(data: data)
        guard try reader.byte() == 101, try reader.number() == requestID else {
            throw ProtocolError(detail: String(localized: "Unexpected SFTP response or request ID"))
        }
        let code = try reader.number()
        let detail = try reader.string()
        _ = try reader.string() // language tag
        guard reader.isAtEnd else { throw ProtocolError(detail: String(localized: "Trailing SFTP response data")) }
        return code == 0 ? .committed : .rejected(code: code, detail: detail)
    }

    private static func uint32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func string(_ value: String) -> Data {
        let bytes = Data(value.utf8)
        return uint32(UInt32(bytes.count)) + bytes
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func makeNonblocking(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else { throw posixError() }
    }

    private static func waitForIO(_ descriptor: Int32, event: Int16, deadline: TimeInterval, cancellation: RemoteProcessGate?) throws {
        while true {
            if cancellation?.isCancelled == true { throw CancellationError() }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw ProtocolError(detail: String(localized: "SFTP operation timed out")) }
            var pollDescriptor = pollfd(fd: descriptor, events: event, revents: 0)
            let result = poll(&pollDescriptor, 1, Int32(min(remaining * 1_000 + 1, cancellation == nil ? 1_000 : 100)))
            if result > 0 { return } // read/write reports HUP/ERR as EOF or errno
            if result < 0, errno != EINTR { throw posixError() }
        }
    }

    private static func writeFrame(_ data: Data, to descriptor: Int32, deadline: TimeInterval, cancellation: RemoteProcessGate,
                                   mutationDidStart: (() -> Void)? = nil) throws {
        let frame = uint32(UInt32(data.count)) + data
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            var admission: RemoteProcessGate? = cancellation
            while offset < bytes.count {
                try waitForIO(descriptor, event: Int16(POLLOUT), deadline: deadline, cancellation: admission)
                func writeChunk() throws -> Int {
                    let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0, errno != EAGAIN, errno != EINTR { throw posixError() }
                    return count
                }
                let count = try admission.map { try $0.whileActive(writeChunk) } ?? writeChunk()
                if count > 0 {
                    if offset == 0, let mutationDidStart {
                        mutationDidStart()
                        admission = nil // Finish this frame and its reply, even after cancellation.
                    }
                    offset += count
                }
            }
        }
    }

    private static func readFrame(from descriptor: Int32, deadline: TimeInterval, cancellation: RemoteProcessGate? = nil) throws -> Data {
        var lengthReader = Reader(data: try readExactly(4, from: descriptor, deadline: deadline, cancellation: cancellation))
        let length = try lengthReader.number()
        guard length > 0, length <= 1_048_576 else {
            throw ProtocolError(detail: String(localized: "Invalid SFTP frame length"))
        }
        return try readExactly(Int(length), from: descriptor, deadline: deadline, cancellation: cancellation)
    }

    private static func readExactly(_ count: Int, from descriptor: Int32, deadline: TimeInterval,
                                    cancellation: RemoteProcessGate?) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(count, 16_384))
        while data.count < count {
            try waitForIO(descriptor, event: Int16(POLLIN), deadline: deadline, cancellation: cancellation)
            let readCount = Darwin.read(descriptor, &buffer, min(buffer.count, count - data.count))
            if readCount > 0 {
                data.append(contentsOf: buffer.prefix(readCount))
            } else if readCount == 0 {
                throw ProtocolError(detail: String(localized: "SFTP connection ended without a complete reply"))
            } else if errno != EAGAIN, errno != EINTR {
                throw posixError()
            }
        }
        return data
    }

    private struct Reader {
        let data: Data
        var offset = 0
        var isAtEnd: Bool { offset == data.count }

        mutating func byte() throws -> UInt8 {
            guard offset < data.count else { throw ProtocolError(detail: String(localized: "Truncated SFTP reply")) }
            defer { offset += 1 }
            return data[data.startIndex + offset]
        }

        mutating func number() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<4 { value = (value << 8) | UInt32(try byte()) }
            return value
        }

        mutating func bytes() throws -> Data {
            let length = Int(try number())
            guard length <= data.count - offset else { throw ProtocolError(detail: String(localized: "Truncated SFTP string")) }
            let start = data.startIndex + offset
            offset += length
            return data[start..<(start + length)]
        }

        mutating func string() throws -> String {
            guard let result = String(data: try bytes(), encoding: .utf8) else {
                throw ProtocolError(detail: String(localized: "Invalid UTF-8 in SFTP reply"))
            }
            return result
        }
    }
}
