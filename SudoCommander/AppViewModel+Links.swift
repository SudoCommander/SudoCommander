// Symbolic link / Finder alias to the selected items, created in the
// opposite panel's folder (Total Commander style).
import Foundation

extension AppViewModel {

    /// Creates a symbolic link or Finder alias for each selected item in the other panel's folder.
    ///
    /// Local folders only. Failures are listed together in one warning.
    func createLinks(_ kind: LinkService.Kind) {
        let source = activePanel
        let target = inactivePanel
        let items = source.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { return }
        guard items.allSatisfy({ $0.url.isFileURL }), target.currentURL.isFileURL,
              !source.isInArchive, !target.isInArchive else {
            statusMessage = String(localized: "Links can only be created between local folders")
            return
        }
        let directory = target.currentURL
        var failures: [String] = []
        var created = 0
        for item in items {
            do {
                try LinkService.create(kind, to: item.url, in: directory)
                created += 1
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
        }
        target.reload()
        if source !== target, source.currentURL.standardizedFileURL == directory.standardizedFileURL {
            source.reload()
        }
        if !failures.isEmpty {
            showWarning(String(localized: "Some links could not be created"),
                        info: failures.joined(separator: "\n"))
            return
        }
        statusMessage = kind == .symbolicLink
            ? String(localized: "Symbolic link(s) created: \(created)")
            : String(localized: "Alias(es) created: \(created)")
    }
}
