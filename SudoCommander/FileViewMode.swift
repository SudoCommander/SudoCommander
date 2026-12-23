import Foundation

/// Display mode of the file list.
///
/// Global (both panels share the mode) and persisted in `UserDefaults`. All modes share
/// the panel model: cursor, selection, sorting, file operations and search. The tile grid
/// adds row-wise arrow keys and optional grouping. Its context menu and drops still lack
/// some table features.
enum FileViewMode: String, CaseIterable, Identifiable {
    /// Compact, dense Norton Commander table (4 columns, 24-pt rows).
    case standard
    /// Larger Finder-style list (same columns, taller rows, larger icons).
    case list
    /// Icon grid (tiles) in Finder style.
    case grid

    var id: String { rawValue }

    /// SF Symbol for the view switcher in the top right.
    var symbolName: String {
        switch self {
        case .standard: return "line.3.horizontal"
        case .list:     return "list.bullet"
        case .grid:     return "square.grid.2x2"
        }
    }

    /// Tooltip in the switcher.
    var help: String {
        switch self {
        case .standard: return String(localized: "Standard – Compact Table")
        case .list:     return String(localized: "List – Larger Finder View")
        case .grid:     return String(localized: "Tiles – Icon Grid Like Finder")
        }
    }
}
