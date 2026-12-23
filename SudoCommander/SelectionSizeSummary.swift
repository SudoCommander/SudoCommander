import Foundation

/// State of a marked folder's size computation, shown in the size column.
enum FolderSizeState: Equatable {
    case computing
    /// `logical` = sum of file contents, `allocated` = bytes occupied on the
    /// volume (cluster rounding, compression, clones).
    case computed(logical: Int64, allocated: Int64)
}

/// Sizes of the current explicit selection for the status line.
struct SelectionSizeSummary: Equatable {
    let logical: Int64
    /// Bytes on disk; `nil` when a selected entry has no measured on-disk figure.
    ///
    /// Remote and archive entries have none, and the resource key can be unavailable.
    /// The status line never prints a guessed "on disk" value.
    let allocated: Int64?
    /// `true` while the size of a marked local folder or package is still being computed.
    let pending: Bool

    /// Sums the sizes of the selected items; pure, testable core.
    ///
    /// Files count directly, folders/packages via their computed size.
    /// - Parameters:
    ///   - items: The listed items.
    ///   - selection: IDs of the selected items; the ".." entry is ignored.
    ///   - folderSizes: Computed sizes of marked folders.
    /// - Returns: The summary, or `nil` when nothing is selected.
    static func make(items: [FileItem], selection: Set<FileItem.ID>,
                     folderSizes: [FileItem.ID: FolderSizeState]) -> SelectionSizeSummary? {
        let selected = items.filter { selection.contains($0.id) && !$0.isParentEntry }
        guard !selected.isEmpty else { return nil }
        var logical: Int64 = 0
        var allocated: Int64 = 0
        var exact = true
        var pending = false
        for item in selected {
            if item.needsComputedSize {
                if case .computed(let l, let a)? = folderSizes[item.id] {
                    logical += l
                    allocated += a
                } else if item.isRemote || item.isArchiveEntry {
                    exact = false
                } else {
                    pending = true
                }
            } else {
                logical += item.size ?? 0
                if let a = item.allocatedSize { allocated += a } else { exact = false }
            }
        }
        return SelectionSizeSummary(logical: logical, allocated: exact ? allocated : nil, pending: pending)
    }
}
