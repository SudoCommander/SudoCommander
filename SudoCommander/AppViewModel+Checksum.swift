// SHA-256 checksum of the selected local files: runs as a cancellable file
// operation (progress banner, Esc), then shows the result with Copy and
// Verify. For a single file, a SHA-256 on the clipboard is compared
// automatically.
import AppKit

extension AppViewModel {

    /// Collects results from the off-main operation for the completion.
    private final class ChecksumBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ChecksumService.Result] = []
        func append(_ result: ChecksumService.Result) { lock.lock(); stored.append(result); lock.unlock() }
        var results: [ChecksumService.Result] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// Local regular files (and symlinks to regular files) among the selection (or the cursor item).
    func checksumCandidates() -> [FileItem] {
        activePanel.selectedOrCursorItems.filter { item in
            guard !item.isParentEntry, !item.isDirectoryOnDisk, item.url.isFileURL else { return false }
            if item.kind == .regularFile { return true }
            guard item.kind == .symbolicLink else { return false }
            let resolved = item.url.resolvingSymlinksInPath()
            return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    /// Computes the SHA-256 of the selected local files as a cancellable operation, then shows the results.
    func computeChecksums() {
        let files = checksumCandidates()
        guard !files.isEmpty else {
            statusMessage = String(localized: "Select one or more local files for the checksum")
            return
        }
        let box = ChecksumBox()
        let total = files.count
        let bytesTotal = files.compactMap(\.size).reduce(0, +)
        runAsyncOperation(
            kind: .checksum,
            destinationName: nil,
            operation: { progress in
                var before: Int64 = 0
                for (index, file) in files.enumerated() {
                    let offset = before
                    let hash = try await ChecksumService.sha256(of: file.url) { done in
                        await progress(OperationProgress(
                            currentItem: index + 1, totalItems: total, itemName: file.name,
                            bytesDone: offset + done, bytesTotal: bytesTotal))
                    }
                    box.append(ChecksumService.Result(name: file.name, sha256: hash))
                    before += file.size ?? 0
                }
                return total
            },
            successMessage: { count in String(localized: "SHA-256 computed: \(count) file(s)") },
            completion: { [weak self] in
                let results = box.results
                guard results.count == total else { return }   // cancelled or failed
                self?.showChecksumResults(results)
            }
        )
    }

    /// Builds an alert that shows the checksums in a monospaced, selectable block (``checksumTextField(_:width:)``).
    ///
    /// The informative text is not used for them: NSAlert hyphenates a
    /// 64-character hash at a line break ("…b41e-"), which reads like part of
    /// the checksum.
    ///
    /// - Parameters:
    ///   - title: The alert's message text.
    ///   - text: The lines with the checksums.
    ///   - note: A sentence for the informative text, or `nil`.
    static func makeChecksumAlert(title: String, text: String, note: String?) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = note ?? ""
        alert.accessoryView = checksumTextField(text)
        return alert
    }

    /// A read-only text block for checksums: monospaced, wrapped at any
    /// character, never hyphenated.
    static func checksumTextField(_ text: String, width: CGFloat = 440) -> NSTextField {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.hyphenationFactor = 0
        paragraph.usesDefaultHyphenation = false
        let field = NSTextField(wrappingLabelWithString: text)
        field.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .paragraphStyle: paragraph
        ])
        field.isSelectable = true
        field.preferredMaxLayoutWidth = width
        field.frame = NSRect(origin: .zero, size: NSSize(width: width, height: field.fittingSize.height))
        return field
    }

    private func showChecksumResults(_ results: [ChecksumService.Result]) {
        let report = ChecksumService.report(results)
        var note: String?
        if results.count == 1,
           let clip = NSPasteboard.general.string(forType: .string),
           let verdict = ChecksumService.matches(results[0].sha256, expected: clip) {
            note = verdict
                ? String(localized: "✓ Matches the checksum on the clipboard.")
                : String(localized: "✗ Does NOT match the checksum on the clipboard.")
        }
        let alert = Self.makeChecksumAlert(title: String(localized: "SHA-256 Checksum"), text: report, note: note)
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Copy"))
        if results.count == 1 { alert.addButton(withTitle: String(localized: "Verify …")) }
        let done = alert.addButton(withTitle: String(localized: "Done"))
        done.keyEquivalent = "\u{1b}"
        Task { @MainActor [weak self] in
            let response = await Self.presentSheetAlert(alert)
            if response == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
                self?.statusMessage = String(localized: "Checksum copied to the clipboard")
            } else if response == .alertSecondButtonReturn, results.count == 1 {
                await self?.verifyChecksum(results[0])
            }
        }
    }

    private func verifyChecksum(_ result: ChecksumService.Result) async {
        let clip = NSPasteboard.general.string(forType: .string).flatMap(ChecksumService.extractSHA256) ?? ""
        guard let expected = await prompt(
            title: String(localized: "Verify SHA-256"),
            message: String(localized: "Expected checksum (e.g. from the download page):"),
            defaultValue: clip, width: 520
        ) else { return }
        guard let verdict = ChecksumService.matches(result.sha256, expected: expected) else {
            showWarning(String(localized: "No SHA-256 checksum found in the input"),
                        info: String(localized: "A SHA-256 checksum has 64 hexadecimal characters."))
            return
        }
        let alert = Self.makeChecksumAlert(
            title: verdict ? String(localized: "Checksum matches") : String(localized: "Checksum does NOT match"),
            text: String(localized: "Computed: \(result.sha256)") + "\n"
                + String(localized: "Expected: \(ChecksumService.extractSHA256(from: expected) ?? "")"),
            note: result.name)
        alert.alertStyle = verdict ? .informational : .warning
        statusMessage = alert.messageText
        _ = await Self.presentSheetAlert(alert)
    }
}
