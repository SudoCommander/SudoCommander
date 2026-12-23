import Foundation

extension PanelViewModel {
    /// Returns the item with `cursorID`; without a cursor the first real item, else the first item.
    nonisolated static func cursorItem(in items: [FileItem], cursorID: FileItem.ID?) -> FileItem? {
        guard let cursorID else { return items.first(where: { !$0.isParentEntry }) ?? items.first }
        return items.first { $0.id == cursorID }
    }

    /// Returns the items a command acts on: the marked items, otherwise the cursor item; never "..".
    nonisolated static func selectedOrCursorItems(
        in items: [FileItem], selection: Set<FileItem.ID>, cursorID: FileItem.ID?
    ) -> [FileItem] {
        let selected = items.filter { selection.contains($0.id) && !$0.isParentEntry }
        if !selected.isEmpty { return selected }
        guard let cursorItem = cursorItem(in: items, cursorID: cursorID),
              !cursorItem.isParentEntry else { return [] }
        return [cursorItem]
    }

    /// Returns the folder the title-bar path shows for a panel.
    ///
    /// For exactly one recursive search hit this is the hit's folder — the path
    /// then shows where "Show in Enclosing Folder" lands. Otherwise it is the panel folder.
    /// - Parameters:
    ///   - currentURL: The panel folder.
    ///   - targets: The items commands act on (`selectedOrCursorItems`).
    nonisolated static func displayedFolder(currentURL: URL, targets: [FileItem]) -> URL {
        guard targets.count == 1, let hit = targets.first, hit.isRecursiveSearchResult else {
            return currentURL
        }
        return hit.url.deletingLastPathComponent()
    }
}
