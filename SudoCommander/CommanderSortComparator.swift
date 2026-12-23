import Foundation

// MARK: - Panel sorting (extracted from PanelViewModel)
//
// The complete sort semantics of the file list as a pure function:
// - the ".." parent entry is ALWAYS first, regardless of direction,
// - folders before files (unless a recursive search flattens the list,
//   or grid grouping already orders by category),
// - grid grouping sorts primarily by category order,
// - size/date/type break ties by localized display name,
// - a folder sorts by its computed size once there is one, otherwise as 0,
// - `ascending` flips only the comparison, never the structural grouping.

/// The sort order of the file list as a pure function.
enum CommanderSortComparator {
    /// Sorts file items for display; ".." always comes first.
    ///
    /// - Parameters:
    ///   - source: The items to sort.
    ///   - key: The sort column.
    ///   - ascending: The direction; flips only the comparison, never the grouping.
    ///   - groupingActive: Whether grid grouping is on; then items are ordered by category first.
    ///   - foldersFirst: Whether folders precede files; ignored while grouping is active.
    ///   - folderSizes: Computed folder sizes; with the size key a folder sorts by its
    ///     logical size, the figure the Size column shows. Folders without one count as 0.
    /// - Returns: The sorted items.
    static func sorted(_ source: [FileItem],
                       key: PanelSortKey,
                       ascending: Bool,
                       groupingActive: Bool,
                       foldersFirst: Bool,
                       folderSizes: [FileItem.ID: FolderSizeState] = [:]) -> [FileItem] {
        source.sorted { lhs, rhs in
            if lhs.isParentEntry { return true }
            if rhs.isParentEntry { return false }
            if groupingActive {
                // Primarily by category (folders first, then PDF, images, …);
                // within a category the sort key applies.
                let lg = GridGrouping.group(for: lhs).order
                let rg = GridGrouping.group(for: rhs).order
                if lg != rg { return lg < rg }
            } else if foldersFirst, lhs.isDirectoryLike != rhs.isDirectoryLike {
                return lhs.isDirectoryLike && !rhs.isDirectoryLike
            }

            let comparison: ComparisonResult
            switch key {
            case .name:
                comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
            case .size:
                // By byte size, ties broken by name. A folder sorts by its
                // computed size once known (`sortSize`).
                let leftSize = sortSize(of: lhs, folderSizes)
                let rightSize = sortSize(of: rhs, folderSizes)
                if leftSize == rightSize {
                    comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
                } else {
                    comparison = leftSize < rightSize ? .orderedAscending : .orderedDescending
                }
            case .modificationDate:
                let leftDate = lhs.modificationDate ?? .distantPast
                let rightDate = rhs.modificationDate ?? .distantPast
                if leftDate == rightDate {
                    comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
                } else {
                    comparison = leftDate < rightDate ? .orderedAscending : .orderedDescending
                }
            case .fileType:
                let typeCompare = lhs.typeDescription.localizedStandardCompare(rhs.typeDescription)
                if typeCompare == .orderedSame {
                    comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
                } else {
                    comparison = typeCompare
                }
            }

            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    /// The size a row sorts by: the computed folder size if there is one, else the item's own.
    private static func sortSize(of item: FileItem, _ folderSizes: [FileItem.ID: FolderSizeState]) -> Int64 {
        if case .computed(let logical, _)? = folderSizes[item.id] { return logical }
        return item.size ?? 0
    }
}
