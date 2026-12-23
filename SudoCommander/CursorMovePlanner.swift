import Foundation

// MARK: - Cursor-key mapping (extracted from AppViewModel)
//
// Pure mapping (key × view mode × grid columns) → cursor decision. In the grid
// ↑/↓ jump a whole row (adjusted at group boundaries) and Page ↑/↓ four rows. In list mode
// ←/→ stay unhandled: a list has no horizontal neighbor. AppViewModel only
// executes the decision against the active panel.

/// One decided cursor action; `unhandled` lets the key fall through.
enum CursorMove: Equatable {
    case delta(Int)
    case first
    case last
    case goUp
    case goBack
    case goForward
    case enter
    case unhandled
}

/// Each group starts a fresh grid row. Slices share the sorted listing's storage
/// and indices, so drawing and cursor movement agree at any panel width.
struct GridSection: Identifiable {
    let id: Int
    let label: String
    let items: ArraySlice<FileItem>
    var range: Range<Int> { items.indices }

    static func sections(in items: [FileItem]) -> [Self] {
        var result: [Self] = []
        var start = 0
        while start < items.count {
            let group = GridGrouping.group(for: items[start])
            var end = start + 1
            while end < items.count, GridGrouping.group(for: items[end]).order == group.order { end += 1 }
            result.append(Self(id: group.order, label: group.label, items: items[start..<end]))
            start = end
        }
        return result
    }
}

/// Maps cursor keys to a ``CursorMove`` for list or grid view; pure and unit-tested.
enum CursorMovePlanner {
    /// Rows a Page ↑/↓ moves in grid mode.
    static let gridPageRows = 4
    /// Default list-mode step of Page ↑/↓; the panel passes its visible rows minus one instead.
    static let listPageItems = 15

    /// Keep the visual column, clamping to the last tile of a shorter adjacent row.
    /// At the outer edges and in a flat grid the panel uses its usual clamped step.
    static func groupedRowTarget(from index: Int, step: Int, sections: [GridSection]) -> Int? {
        guard let group = sections.firstIndex(where: { $0.range.contains(index) }) else { return nil }
        let current = sections[group].range
        let columns = max(1, abs(step))
        let column = (index - current.lowerBound) % columns
        if step > 0 {
            if index - column + columns < current.upperBound {
                return min(index + columns, current.upperBound - 1)
            }
            guard group + 1 < sections.count else { return nil }
            let next = sections[group + 1].range
            return min(next.lowerBound + column, next.upperBound - 1)
        }
        if index - current.lowerBound >= columns { return index - columns }
        guard group > 0 else { return nil }
        let previous = sections[group - 1].range
        let last = previous.upperBound - 1
        let lastRow = last - (previous.count - 1) % columns
        return min(lastRow + column, last)
    }

    /// Decides the cursor action for a key press.
    ///
    /// - Parameters:
    ///   - key: The pressed key.
    ///   - isGrid: Whether the panel shows the grid instead of the list.
    ///   - rawColumns: The number of grid columns; values below 1 are treated as 1.
    ///   - rawPageItems: Items a Page ↑/↓ moves in list mode (the visible rows
    ///     minus one); values below 1 are treated as 1.
    /// - Returns: The cursor action, or `.unhandled` if the key should fall through.
    static func move(for key: CommanderKey, isGrid: Bool, columns rawColumns: Int,
                     pageItems rawPageItems: Int = listPageItems) -> CursorMove {
        let columns = max(1, rawColumns)
        let listPageItems = max(1, rawPageItems)
        switch key {
        case .up: return .delta(isGrid ? -columns : -1)
        case .down: return .delta(isGrid ? columns : 1)
        case .left: return isGrid ? .delta(-1) : .unhandled
        case .right: return isGrid ? .delta(1) : .unhandled
        case .pageUp: return .delta(isGrid ? -columns * gridPageRows : -listPageItems)
        case .pageDown: return .delta(isGrid ? columns * gridPageRows : listPageItems)
        case .home: return .first
        case .end: return .last
        case .commandUp: return .goUp
        case .commandDown: return .last
        case .commandLeft: return .goBack
        case .commandRight: return .goForward
        case .enter: return .enter
        case .backspace: return .goUp
        default: return .unhandled
        }
    }
}
