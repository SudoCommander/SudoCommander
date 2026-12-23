import Foundation

// MARK: - Operation kind + state (extracted from AppViewModel)
//
// Pure value types, testable without a UI (SmokeTests pin the icon/verb
// mapping). They stay nested in AppViewModel, so call sites keep the name
// `AppViewModel.OperationKind`.

extension AppViewModel {
    /// Kind of the running file operation.
    ///
    /// Icon and verb come from a `switch`, independent of the UI language; the
    /// translation happens only at the display boundary. A localized string
    /// must never serve as a `switch` sentinel.
    enum OperationKind: Equatable {
        case copy, move, delete, duplicate, compare, compress, extract, upload, download, checksum, createFolder, rename, copilotPlan

        /// SF Symbol for the banner icon (language-independent).
        var iconSystemName: String {
            switch self {
            case .copy: return "folder.fill"
            case .move: return "folder"
            case .delete: return "trash"
            case .duplicate: return "doc.on.doc"
            case .compare: return "rectangle.on.rectangle.angled"
            case .compress: return "archivebox"
            case .extract: return "archivebox"
            case .upload: return "arrow.up.circle"
            case .download: return "arrow.down.circle"
            case .checksum: return "number.circle"
            case .createFolder: return "folder.badge.plus"
            case .rename: return "pencil"
            case .copilotPlan: return "list.bullet.clipboard"
            }
        }

        /// Localized display verb for the banner header.
        var localizedVerb: String {
            switch self {
            case .copy: return String(localized: "Copy")
            case .move: return String(localized: "Move")
            case .delete: return String(localized: "Delete")
            case .duplicate: return String(localized: "Duplicate")
            case .compare: return String(localized: "Compare")
            case .compress: return String(localized: "Compressing")
            case .extract: return String(localized: "Extracting")
            case .upload: return String(localized: "Upload")
            case .download: return String(localized: "Download")
            case .checksum: return String(localized: "Computing checksum")
            case .createFolder: return String(localized: "Creating folder")
            case .rename: return String(localized: "Rename")
            case .copilotPlan: return String(localized: "Applying changes")
            }
        }
    }

    /// State of the file operation that the progress banner shows.
    ///
    /// `.running` carries the kind, the 1-based item `current` of `total`, the
    /// name of the current item and the byte progress (`bytesTotal` is `nil`
    /// without a byte total). `destinationName` is the target folder's display
    /// name for the banner header, `nil` without a meaningful target.
    /// `startedAt` is the start time for the remaining-time estimate.
    enum OperationState: Equatable {
        case idle
        case running(
            kind: OperationKind,
            current: Int,
            total: Int,
            currentItem: String,
            bytesDone: Int64,
            bytesTotal: Int64?,
            destinationName: String?,
            startedAt: Date
        )
    }
}
