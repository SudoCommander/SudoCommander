import Foundation

/// Identifies the left or the right panel.
///
/// The raw values are part of persisted `UserDefaults` keys, for example
/// `SudoCommander.PanelTabs.left`. Renaming a case loses the saved tabs and search settings.
enum PanelSide: String, CaseIterable {
    case left
    case right

    /// The panel on the other side.
    var opposite: PanelSide {
        self == .left ? .right : .left
    }
}
