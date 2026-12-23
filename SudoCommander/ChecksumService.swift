import Foundation
import CryptoKit

/// SHA-256 checksums of local files: compute,
/// copy in `shasum -a 256` format, verify against an expected value.
enum ChecksumService {
    /// A file name paired with its lowercase hex SHA-256.
    struct Result: Equatable, Sendable {
        let name: String
        let sha256: String
    }

    private static let chunkSize = 4 * 1024 * 1024

    /// Computes the SHA-256 of a file by streaming it in 4 MB chunks.
    ///
    /// Constant memory, cancellable per chunk. `nonisolated async` runs off
    /// the main thread.
    ///
    /// - Parameters:
    ///   - url: The file to hash.
    ///   - onBytes: Optional callback that receives the bytes hashed so far after each chunk.
    /// - Returns: The digest as a lowercase 64-digit hex string.
    /// - Throws: `CancellationError` if the task is cancelled; errors from opening or
    ///   reading the file via `FileHandle` are rethrown.
    nonisolated static func sha256(
        of url: URL,
        onBytes: (@Sendable (Int64) async -> Void)? = nil
    ) async throws -> String {
        // Refuse FIFOs, devices and directories before open(O_RDONLY) can block
        // indefinitely and freeze the operation slot.
        let resolved = url.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        var hasher = SHA256()
        var done: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
            hasher.update(data: data)
            done += Int64(data.count)
            await onBytes?(done)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts the first SHA-256 hex token from `text`.
    ///
    /// Accepts a bare hash, a `shasum` line or a line copied from a download page.
    ///
    /// - Returns: The first token of exactly 64 hex digits, lowercased; `nil` if none.
    static func extractSHA256(from text: String) -> String? {
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        let tokens = text.components(separatedBy: hex.inverted)
        return tokens.first { $0.count == 64 }?.lowercased()
    }

    /// Compares a computed hash with the SHA-256 found in `expected` (case-insensitive).
    ///
    /// - Returns: `true`/`false` for a match/mismatch, `nil` if `expected` holds no SHA-256.
    static func matches(_ actual: String, expected: String) -> Bool? {
        extractSHA256(from: expected).map { $0 == actual.lowercased() }
    }

    /// Formats results like `shasum -a 256` / `sha256sum`: "<hash>  <name>" per line.
    static func report(_ results: [Result]) -> String {
        results.map { "\($0.sha256)  \($0.name)" }.joined(separator: "\n")
    }
}
