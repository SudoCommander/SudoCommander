import Foundation

enum CopilotInventoryScope: String, CaseIterable, Sendable {
    case selection, folder, active, both
}

enum CopilotAnalysisDefault: String, CaseIterable {
    case ask, active, both
}

enum CopilotAnalysisStage: CaseIterable {
    case scope, review, files, excerpts, results, plan, report
}

/// This local state is deliberately not Encodable. Only the approved projection
/// of the inventory can cross the service boundary.
struct CopilotInventoryRequest: Equatable, Sendable {
    let source: URL
    let destination: URL?
    let scope: CopilotInventoryScope
    let recursive: Bool
    let selection: [FileItem]
}

struct CopilotFileStamp: Equatable, Sendable {
    let identity: DirectoryWatcher.Identity
    let size: Int64
    let isDirectory: Bool
    private let mode: mode_t
    private let modifiedSeconds: time_t
    private let modifiedNanos: Int
    private let changedSeconds: time_t
    private let changedNanos: Int

    var modified: Date {
        Date(timeIntervalSince1970: TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanos) / 1e9)
    }

    init(_ url: URL) throws {
        var info = stat()
        guard url.isFileURL, url.host?.isEmpty != false, !url.path.utf8.contains(0), lstat(url.path, &info) == 0 else {
            throw CopilotAnalysisError.stale
        }
        try self.init(info)
    }

    init(_ info: stat) throws {
        mode = info.st_mode
        isDirectory = mode & S_IFMT == S_IFDIR
        guard isDirectory || mode & S_IFMT == S_IFREG else { throw CopilotAnalysisError.stale }
        identity = DirectoryWatcher.Identity(device: info.st_dev, inode: info.st_ino)
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

struct CopilotInventoryEntry: Identifiable, Equatable, Sendable {
    let id: Int
    let isTarget: Bool
    let relativePath: String
    let url: URL
    let stamp: CopilotFileStamp

    var isDirectory: Bool { stamp.isDirectory }
    var size: Int64 { isDirectory ? 0 : stamp.size }
    var modified: Date { stamp.modified }
}

struct CopilotInventory: Equatable, Sendable {
    let request: CopilotInventoryRequest
    let sourceStamp: CopilotFileStamp
    let destinationStamp: CopilotFileStamp?
    let entries: [CopilotInventoryEntry]
    let skipped: Int
    let truncated: Bool
}

enum CopilotPlanKind: String, Codable, CaseIterable, Sendable {
    case createFolder, copy, move, rename
}

struct CopilotPlanStep: Codable, Equatable, Sendable {
    let kind: CopilotPlanKind
    let ids: [Int]
    let isTarget: Bool
    let folder: String
    let name: String
}

struct CopilotChange: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: CopilotPlanKind
    let source: URL?
    let target: URL
}

struct CopilotChangePlan: Equatable, Sendable {
    let inventory: CopilotInventory
    let steps: [CopilotPlanStep]
    let changes: [CopilotChange]
}

struct CopilotChangeReport: Equatable, Sendable {
    let completed: [CopilotChange]
    let pending: [CopilotChange]
    let uncertain: [CopilotChange]
    let message: String
}

enum CopilotAnalysisError: LocalizedError {
    case stale, changedRecipient

    var errorDescription: String? {
        switch self {
        case .stale: return String(localized: "The files or panels changed. Request a new preview.")
        case .changedRecipient: return String(localized: "The connection changed. Review the list again.")
        }
    }
}
