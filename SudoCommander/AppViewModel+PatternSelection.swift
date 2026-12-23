// Marking by pattern: + select, - deselect, * invert, ⌥+ same extension
// (Total Commander style; characters, so they work without a numeric keypad).
import Foundation

extension AppViewModel {

    /// Handles the marking keys (`+`, `-`, `*`, `⌥+`); returns `false` for every other key.
    func handleMarkingKey(_ key: CommanderKey) -> Bool {
        switch key {
        case .markPattern: markByPattern(select: true)
        case .unmarkPattern: markByPattern(select: false)
        case .invertMarks: invertMarks()
        case .markSameExtension: markSameExtension()
        default: return false
        }
        return true
    }

    /// Asks for a pattern, then adds matches to (or removes them from) the
    /// active panel's marks.
    func markByPattern(select: Bool) {
        let panel = activePanel
        let preset = PatternSelection.defaultPattern(cursor: panel.cursorItem)
        Task { [weak self] in
            guard let self else { return }
            guard let input = await self.prompt(
                title: select ? String(localized: "Select by Pattern") : String(localized: "Deselect by Pattern"),
                message: String(localized: "Pattern, e.g. *.pdf — several separated by “;”, folders with a trailing “/”:"),
                defaultValue: preset
            ) else { return }
            self.applyPattern(input, select: select, to: panel)
        }
    }

    /// Applies `input` to `panel`'s marks and reports the result.
    func applyPattern(_ input: String, select: Bool, to panel: PanelViewModel) {
        let pattern = input.trimmingCharacters(in: .whitespaces)
        guard !PatternSelection.patterns(from: pattern).isEmpty else { return }
        let matched = PatternSelection.matchingIDs(in: panel.items, input: pattern)
        guard !matched.isEmpty else {
            statusMessage = String(localized: "No items match “\(pattern)”")
            return
        }
        panel.setSelection(select ? panel.selection.union(matched) : panel.selection.subtracting(matched))
        reportSelection(of: panel)
    }

    /// Inverts the marks of files only; folder marks stay as they are, so inverting never marks a folder.
    func invertMarks() {
        let panel = activePanel
        let files = Set(panel.items.filter { !$0.isParentEntry && !$0.isDirectoryLike }.map(\.id))
        let keptFolders = panel.selection.subtracting(files)
        panel.setSelection(keptFolders.union(files.subtracting(panel.selection)))
        reportSelection(of: panel)
    }

    /// Marks the files with the cursor file's extension (`⌥+`).
    func markSameExtension() {
        let panel = activePanel
        guard let pattern = PatternSelection.sameExtensionPattern(cursor: panel.cursorItem) else {
            statusMessage = String(localized: "No file with an extension under the cursor")
            return
        }
        applyPattern(pattern, select: true, to: panel)
    }
}
