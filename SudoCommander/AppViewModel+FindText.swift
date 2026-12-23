// "Find text" (⌥F7, as Alt+F7 in Total Commander): switches the active panel's
// search field to the "Content" mode — the typed words are searched inside the
// files of the folder and its subfolders.
import Foundation

extension AppViewModel {

    /// Switches the active panel to the content search and focuses its search field.
    func findTextInFiles() {
        let panel = activePanel
        guard !panel.isRemote, !panel.isInArchive else {
            statusMessage = String(localized: "Text search works in local folders only")
            return
        }
        panel.setSearchIncludesSubfolders(true)
        if !panel.searchInContent { panel.searchInContent = true }
        panel.focusSearch()
        statusMessage = String(localized: "Search file contents: type the text to find")
    }
}
