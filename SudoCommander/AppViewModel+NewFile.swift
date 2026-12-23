import Foundation

extension AppViewModel {
    /// Creates a new file from a template (File ▸ New File, or "New ▸" in the context menu).
    ///
    /// Local folders only. Text, Word and Google Doc ask for a name. The web
    /// link asks for the URL and derives the name from its host.
    func createFromTemplate(_ template: FileTemplate) {
        guard !activePanel.isRemote, !activePanel.isInArchive else {
            statusMessage = String(localized: "New files can only be created in local folders.")
            return
        }
        // The folder is captured before the name sheet: the Finder service can
        // move the active panel to another folder meanwhile.
        let parent = activePanel.currentURL
        Task { [weak self] in
            guard let self else { return }
            guard let (fileName, urlString) = await self.resolveNewFileName(for: template) else { return }
            do {
                let contents = try template.makeContents(url: urlString)
                let created = try self.operations.createFile(named: fileName, contents: contents, in: parent)
                self.reloadPanels(showing: parent, focusURL: created)
                self.statusMessage = String(localized: "Created: \(created.lastPathComponent)")
            } catch {
                self.showError(error)
            }
        }
    }

    /// Asks for a file name, or for the web link's URL.
    ///
    /// - Returns: The file name with extension and, for the web link, the URL;
    ///   `nil` if cancelled or empty.
    private func resolveNewFileName(for template: FileTemplate) async -> (name: String, url: String?)? {
        if template.needsURL {
            // An invalid address comes back in the dialog, with the reason.
            var proposed = "https://"
            while true {
                guard let entered = await prompt(
                    title: template.defaultBaseName,
                    message: String(localized: "Website address (URL):"),
                    defaultValue: proposed
                ) else { return nil }
                if let normalized = FileTemplate.normalizedWebURL(entered) {
                    let base = FileTemplate.webLinkBaseName(from: normalized)
                    return (FileTemplate.ensureExtension(base, ext: template.fileExtension), normalized)
                }
                await presentError(FileOperationError(message: String(localized: "Not a valid web address.")))
                proposed = entered
            }
        }

        guard let entered = await prompt(
            title: String(localized: "New File"),
            message: String(localized: "File name:"),
            defaultValue: template.defaultBaseName
        ) else { return nil }
        let trimmed = entered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = String(localized: "No file name entered")
            return nil
        }
        return (template.fileName(for: trimmed), nil)
    }
}
