// Shared file-operation types (batch errors, progress, conflict decisions),
// split out of FileOperationService.swift (file split).
import Foundation

/// Aggregated result of a batch operation in which at least one item failed.
///
/// Batch entry points of ``FileOperationService`` keep processing the remaining
/// items after a per-item failure and throw this error at the end. The
/// description lists the first five failures plus a remainder count. A later
/// failure that names an entry the engine left behind under a hidden name is
/// listed as well (``namesKeptEntry(_:)``).
struct FileOperationBatchError: LocalizedError {
    /// Localized name of the operation (e.g. "Copy", "Move").
    let action: String
    /// Number of items that completed successfully.
    let succeededCount: Int
    /// One "name: reason" line per failed item.
    let failures: [String]
    /// Additional non-fatal notes appended to the description.
    var warnings: [String] = []
    /// Recovery paths (e.g. preserved backups) that must reach the user.
    var recoveryDetails: [String] = []
    /// Entries in `failures` whose SFTP move may actually have succeeded.
    var unconfirmedMoveIndices: Set<Int> = []

    /// How many failures the description lists before it sums up the rest.
    static let shownFailureCount = 5
    /// How many further failures that name a kept entry it lists on top.
    static let shownKeptEntryCount = 20
    /// The name prefix of every hidden entry the app creates next to the user's files.
    static let hiddenEntryPrefix = ".sudocommander-"

    /// Whether a failure line names an entry the engine left on disk under a hidden name.
    ///
    /// That is a replaced old version, a moved original or an incomplete copy
    /// that could not be removed. The user finds such an entry only through this
    /// line, so the description never drops it for length.
    static func namesKeptEntry(_ line: String) -> Bool {
        line.contains(hiddenEntryPrefix)
    }

    var errorDescription: String? {
        // A missing SFTP reply requires inspection of both paths. Include the
        // original failure line once, outside the limit on ordinary errors.
        let later = failures.dropFirst(Self.shownFailureCount)
        let uncertain = later.indices.filter(unconfirmedMoveIndices.contains)
        let ordinary = later.indices.filter { !unconfirmedMoveIndices.contains($0) }
        let keptLater = ordinary.filter { Self.namesKeptEntry(failures[$0]) }
        let extra = (uncertain + keptLater.prefix(Self.shownKeptEntryCount)).sorted()
        let shown = Array(failures.prefix(Self.shownFailureCount)) + extra.map { failures[$0] }
        let shownFailures = shown.joined(separator: "\n")
        // A lost reply can be both the reason and a recovery notice. Compare
        // only visible lines (including nested items) and preserve exact path
        // spelling. Keep the unfiltered recovery data on the error itself.
        let isUpload = !recoveryDetails.isEmpty && action == String(localized: "Upload")
        let visible = shownFailures + "\n"
        let additional = recoveryDetails.filter { detail in
            !isUpload || visible.range(of: ": " + detail + "\n", options: .literal) == nil
        }
        // A single unconfirmed request may have reached the server. Its own
        // message gives the outcome, even when a parent adds a folder warning.
        if succeededCount == 0, failures.count == 1, !unconfirmedMoveIndices.isEmpty || additional.count < recoveryDetails.count {
            return (failures + warnings + additional).joined(separator: "\n")
        }
        var remaining = failures.count > shown.count
            ? String(localized: "\n… and \(failures.count - shown.count) more errors")
            : ""
        let unlistedKept = keptLater.count - min(keptLater.count, Self.shownKeptEntryCount)
        if unlistedKept > 0 {
            // Too many to list: say where they are, so none stays behind unseen.
            remaining += "\n" + String(localized:
                "\(unlistedKept) of them left a hidden item in the destination folder. Its name begins with “\(Self.hiddenEntryPrefix)”.")
        }
        let unconfirmedMoves = unconfirmedMoveIndices.count
        if unconfirmedMoves > 0 {
            let failed = failures.count - unconfirmedMoves
            let summary = String(localized:
                "Move results · Confirmed: \(succeededCount) · Failed: \(failed) · Unconfirmed: \(unconfirmedMoves)")
            return ([summary, shownFailures + remaining] + warnings + additional).joined(separator: "\n")
        }
        // Nothing succeeded: say "failed". "Partially failed" would suggest that
        // part of the batch was done.
        let failureMessage = succeededCount == 0
            ? String(localized: "\(action) failed.\n\(shownFailures)\(remaining)")
            : String(localized:
                "\(action) partially failed. Succeeded: \(succeededCount), failed: \(failures.count).\n\(shownFailures)\(remaining)")
        return ([failureMessage] + warnings + additional).joined(separator: "\n")
    }

    /// Formats one failed upload for its parent batch. The caller collects
    /// warnings and recovery paths separately with `recoveryDetails(for:)`.
    static func uploadFailure(_ name: String, error: Error) -> String {
        guard var nested = error as? FileOperationBatchError else {
            return "\(name): \(error.localizedDescription)"
        }
        if nested.succeededCount == 0, nested.failures.count == 1 {
            return "\(name): \(nested.failures[0])"
        }
        // Keep the child counts and truncation rules. Only the parent's
        // description should append the separately propagated notices.
        nested.warnings = []
        nested.recoveryDetails = []
        return "\(name): \(nested.localizedDescription)"
    }

    /// Extracts the recovery lines carried by `error`.
    ///
    /// Recovery paths must survive nested batches and the five-failure limit of
    /// `errorDescription`.
    ///
    /// - Returns: The message of a ``RemoteUploadRecoveryError``, the recovery details
    ///   plus warnings of a ``FileOperationBatchError``, or an empty array for any other error.
    static func recoveryDetails(for error: Error) -> [String] {
        if let recovery = error as? RemoteUploadRecoveryError { return [recovery.message] }
        if let change = error as? UnconfirmedRemoteChange { return [change.localizedDescription] }
        guard let batch = error as? FileOperationBatchError else { return [] }
        return batch.recoveryDetails + batch.warnings
    }
}

/// A remote upload failure whose message names a recovery path the user must see.
struct RemoteUploadRecoveryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A cancelled remote upload that still carries warnings or recovery paths.
///
/// Cancellation still stops the batch, but cannot erase earlier recovery data.
struct RemoteUploadInterruption: LocalizedError {
    let details: [String]
    var errorDescription: String? { ([String(localized: "Upload cancelled")] + details).joined(separator: "\n") }

    /// Builds the error to throw when an upload is cancelled.
    ///
    /// - Parameters:
    ///   - warnings: Non-fatal notes collected so far.
    ///   - recovery: Recovery paths collected so far.
    ///   - previous: Details from an earlier interruption that must be kept.
    /// - Returns: A plain `CancellationError` when there are no details, otherwise a
    ///   ``RemoteUploadInterruption`` carrying all of them.
    static func cancellation(warnings: [String], recovery: [String], previous: [String] = []) -> Error {
        let details = warnings + recovery + previous
        return details.isEmpty ? CancellationError() : RemoteUploadInterruption(details: details)
    }

    /// Throws if the current task is cancelled, preserving the given details.
    ///
    /// - Parameters:
    ///   - warnings: Non-fatal notes collected so far.
    ///   - recovery: Recovery paths collected so far.
    /// - Throws: `CancellationError` (no details) or ``RemoteUploadInterruption``
    ///   when the current task is cancelled.
    static func check(warnings: [String], recovery: [String] = []) throws {
        if Task.isCancelled { throw cancellation(warnings: warnings, recovery: recovery) }
    }
}

/// Collects non-fatal warnings of a remote upload and tracks whether they were
/// already reported as part of a failure.
@MainActor
final class RemoteUploadWarnings {
    var messages: [String] = []
    var includedInFailure = false

    /// Marks the warnings as reported in a failure message.
    ///
    /// - Returns: The collected warning messages.
    func includeInFailure() -> [String] {
        includedInFailure = true
        return messages
    }
}

/// A single file-operation failure with a localized, user-facing message.
struct FileOperationError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// The path in a pending rename no longer identifies the listed entry.
struct RenameSourceChanged: LocalizedError {
    var errorDescription: String? {
        String(localized: "The original item is no longer at this path. Select the item again before renaming it.")
    }
}

/// Progress snapshot of a running file operation.
///
/// `bytesTotal` is `nil` when the operation has no byte total: move, trash,
/// permanent delete, remote transfers and archive steps. Copy and duplicate
/// report one, folders included; so does the checksum. For `nil` or 0 the
/// banner shows an indeterminate bar.
struct OperationProgress: Equatable, Sendable {
    let currentItem: Int       // 1-based
    let totalItems: Int
    let itemName: String
    let bytesDone: Int64       // cumulative over all items so far
    let bytesTotal: Int64?     // nil = unknown

    /// The current position can refer to an unfinished item, even the first one.
    /// A cancellation before the first progress update has no position to show.
    static func cancellationMessage(for action: String, current: Int, total: Int) -> String {
        guard current > 0, current <= total else { return String(localized: "\(action) cancelled") }
        return String(localized: "\(action) cancelled · Last position \(current) of \(total)")
    }
}

/// Resolution options for a name conflict during copy/move.
///
/// As in Norton Commander, the manager asks what to do with an existing
/// destination.
enum FileOperationConflictResolution: Equatable, Sendable {
    /// Replace the existing destination.
    ///
    /// A file is replaced only once the new copy is complete. The old version
    /// goes to the Trash, or is deleted on a volume without one. An existing
    /// folder is merged, never replaced.
    case overwrite
    /// Skip this item; other items in the batch operation
    /// continue to be processed as normal.
    case skip
    /// Keep both: use a free name with a counter ("Name 2.ext", "Name 3.ext", …).
    ///
    /// Also the non-destructive fallback when no resolver is passed.
    case rename
}

/// Decision of the UI layer on a conflict.
///
/// `applyToAll` locks the resolution for the rest of the running batch, e.g.
/// when F5 copies 20 files that a compare marked as different.
struct FileOperationConflictDecision: Equatable, Sendable {
    let resolution: FileOperationConflictResolution
    let applyToAll: Bool
}

/// Complete local copies of a remote download batch plus per-item failures.
struct RemoteDownloadResult {
    /// One URL per completely transferred item, each in its own subfolder.
    var downloaded: [URL] = []
    var failures: [String] = []
}
