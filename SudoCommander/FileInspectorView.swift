import SwiftUI
import AppKit

/// Request for the hex/text inspector (⇧F3).
struct FileInspectorRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// For remote files: the folder of the downloaded temporary copy, removed
    /// when the inspector sheet closes.
    var tempDirectory: URL?
    /// Opened from a content search: the text to find (see `ViewerFind`).
    var findText: String?
}

/// File inspector (⇧F3) in the style of Norton Commander's viewer: a file as text or as a hex dump.
///
/// The text mode is encoding-tolerant and read-only. The hex dump shows offset, 16 bytes and ASCII per line.
/// The inspector works on any file, e.g. to read the magic bytes and headers of a PDF, an image or a binary.
/// The hex dump has a search and an edit mode that overwrites bytes (``HexEditBuffer``).
/// Remote files stay read-only.
struct FileInspectorView: View {
    let request: FileInspectorRequest
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppViewModel
    @StateObject private var buffer: HexEditBuffer
    @State private var editing = false

    init(request: FileInspectorRequest) {
        self.request = request
        _buffer = StateObject(wrappedValue: HexEditBuffer(url: request.url))
    }

    #if DEBUG
    /// Host the inspector with pending edits or in text mode without opening a sheet.
    init(testingBuffer buffer: HexEditBuffer, mode: Mode, findText: String? = nil) {
        request = FileInspectorRequest(url: buffer.url, findText: findText)
        _buffer = StateObject(wrappedValue: buffer)
        _mode = State(initialValue: mode)
    }
    #endif

    enum Mode: String, CaseIterable, Identifiable {
        case text = "Text", hex = "Hex"
        var id: String { rawValue }

        /// The picker label: `Text(rawValue)` would be verbatim, never localized.
        var title: LocalizedStringKey {
            switch self {
            case .text: return "Text"
            case .hex: return "Hex"
            }
        }
    }

    @State private var mode: Mode = .hex
    @State private var text = ""
    /// Bumped whenever `text` is loaded (the code view applies text by generation).
    @State private var textGeneration = 0
    @State private var loadError: String?
    @State private var note: String?
    @State private var zoom: CGFloat = 1.0
    // Hex search (text in several encodings or hex bytes, see HexSearch).
    @State private var query = ""
    @State private var searchedQuery = ""
    @State private var matches: [HexSearch.Match] = []
    @State private var currentMatch: Int?
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    /// Text mode loads at most this much, so large or binary files are not read fully into a String.
    ///
    /// The hex mode is memory-mapped and lazy and has no such limit.
    private static let maxTextBytes = SourceEditorPolicy.maxLoadableBytes

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(request.url.lastPathComponent)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                if mode == .text, loadError == nil {
                    ZoomControls(zoom: $zoom, resetToken: appModel.viewerZoomResetToken)
                }
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 130)
                Button("Done") { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            if mode == .hex, loadError == nil {
                HStack(spacing: 10) {
                    hexSearchBar
                    Spacer()
                    hexEditBar
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            Divider()
            content
        }
        .frame(width: 900, height: 620)
        // With unsaved changes, the sheet closes only through the confirmation.
        .interactiveDismissDisabled(buffer.isModified)
        .onAppear {
            // Preload the text (at most 8 MB). The hex buffer is memory-mapped
            // and lazy, so switching modes is instant either way.
            loadText()
            updateNote()
            if let term = request.findText {
                query = term
                runSearch()
            }
        }
        .onChange(of: mode) { _, _ in updateNote() }
        // Hits describe a snapshot. Keep the query, but never let Return
        // navigate an outdated list or rescan a large file on every keystroke.
        // Observe edits directly so the view need not retain a second edit map.
        .onReceive(buffer.$edits.dropFirst()) { _ in
            if !searchedQuery.isEmpty { clearSearchResults() }
        }
        // ⌘F: the hex search field; the text mode opens its own find bar.
        .onChange(of: appModel.sourceViewerFindToken) { _, _ in
            if mode == .hex { searchFocused = true }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var hexSearchBar: some View {
        HStack(spacing: 4) {
            TextField("Find text or hex (4D 5A)", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 190)
                .focused($searchFocused)
                .onSubmit { query == searchedQuery ? step(1) : runSearch() }
                .help("Text is found in UTF-8, UTF-16 and ANSI (case-insensitive); hex bytes as “4D 5A” or “0x4D5A”")
            Button { step(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(matches.isEmpty)
                .accessibilityLabel("Previous match")
                .help("Previous match")
            Button { step(1) } label: { Image(systemName: "chevron.right") }
                .disabled(matches.isEmpty)
                .accessibilityLabel("Next match")
                .help("Next match")
            Text(matchLabel)
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
                .frame(minWidth: 70, alignment: .leading)
        }
    }

    /// Whether the edit mode is available: a local, non-empty, writable file.
    private var canEdit: Bool {
        request.tempDirectory == nil && buffer.count > 0
            && FileManager.default.isWritableFile(atPath: buffer.resolvedURL.path)
    }

    private var hexEditBar: some View {
        HStack(spacing: 8) {
            if editing {
                Text(verbatim: String(format: "0x%08llX", Int64(buffer.cursor)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .help("Offset of the cursor")
            }
            if buffer.isModified {
                Text("Changed bytes: \(buffer.edits.count)")
                    .font(.caption)
                    .foregroundStyle(Color.themeWarningText)
            }
            // By `canUndo`, not `isModified`: after 41 → FF → 41 nothing is changed,
            // but the history (back to FF) must stay reachable.
            if buffer.canUndo {
                Button { buffer.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .keyboardShortcut("z", modifiers: .command)
                    .accessibilityLabel("Undo the last change (⌘Z)")
                    .help("Undo the last change (⌘Z)")
            }
            if buffer.isModified {
                Button("Save …") { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .help("Write the changed bytes into the file (⌘S)")
            }
            Toggle(isOn: $editing) { Label("Edit", systemImage: "pencil") }
                .toggleStyle(.button)
                .disabled(!canEdit)
                .help(editHelp)
        }
    }

    private var editHelp: String {
        if request.tempDirectory != nil { return String(localized: "Remote files are read-only in this view") }
        if !canEdit { return String(localized: "No write permission for this file") }
        return String(localized: "Overwrite bytes: click a byte, type hex digits or characters (⇥ switches the column)")
    }

    /// Asks for confirmation, then writes the changed bytes.
    ///
    /// - Returns: `true` when the file was saved.
    @discardableResult
    private func save() -> Bool {
        guard let keepBackup = HexEditPrompts.confirmSave(fileName: request.url.lastPathComponent,
                                                          changedBytes: buffer.edits.count,
                                                          isProgram: buffer.looksLikeProgram) else { return false }
        do {
            let backup = try buffer.save(keepBackup: keepBackup)
            loadText()
            updateNote()
            // New size/date, and the backup copy appears in the list.
            appModel.left.reload()
            appModel.right.reload()
            if let backup {
                let backupName = HexEditBuffer.backupDisplayName(backup, openedFrom: request.url)
                note = String(localized: "Saved — backup: \(backupName)")
            } else {
                note = String(localized: "Saved")
            }
            return true
        } catch {
            if let failure = error as? HexEditBuffer.InterruptedWrite {
                if failure.requiresReopen { editing = false }
                else { loadText() }
                appModel.reloadPanels(showing: buffer.resolvedURL.deletingLastPathComponent())
                updateNote()
            }
            HexEditPrompts.showError(error)
            return false
        }
    }

    private func close() {
        if buffer.isModified {
            switch HexEditPrompts.confirmClose(fileName: request.url.lastPathComponent) {
            case .save: guard save() else { return }
            case .discard: buffer.discardChanges()
            case .cancel: return
            }
        }
        dismiss()
    }

    private var matchLabel: String {
        guard !searchedQuery.isEmpty else { return "" }
        if searchTask != nil { return String(localized: "Searching …") }
        guard let currentMatch, !matches.isEmpty else { return String(localized: "Not found") }
        return String(localized: "\(currentMatch + 1) of \(matches.count)")
    }

    private func clearSearchResults() {
        searchTask?.cancel()
        searchTask = nil
        searchedQuery = ""
        matches = []
        currentMatch = nil
    }

    /// Searches the whole file off the main thread and jumps to the first match.
    private func runSearch() {
        clearSearchResults()
        let text = query
        guard !text.isEmpty, buffer.count > 0 else { return }
        searchedQuery = text
        let (data, edits, findText) = (buffer.base, buffer.edits, request.findText)
        searchTask = Task {
            let found = await Self.searchMatches(in: data, edits: edits, query: text, handedOver: findText)
            guard !Task.isCancelled, text == searchedQuery else { return }
            matches = found
            currentMatch = found.isEmpty ? nil : 0
            searchTask = nil
        }
    }

    /// Searches the current content, unsaved changes included.
    ///
    /// The term handed over from the content search is always text (see `HexSearch.Interpretation`);
    /// a typed query may be hex.
    nonisolated static func searchMatches(in data: Data, edits: [Int: UInt8], query: String,
                                          handedOver findText: String?) async -> [HexSearch.Match] {
        let interpretation = HexSearch.interpretation(of: query, handedOver: findText)
        return await HexSearch.Source(base: data, edits: edits).backgroundMatches(query: query,
                                                                                 interpretation: interpretation)
    }

    private func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        let current = currentMatch ?? -1
        currentMatch = (current + delta + matches.count) % matches.count
    }

    @ViewBuilder private var content: some View {
        if let failure = buffer.interruptedWrite, failure.requiresReopen {
            Text(failure.localizedDescription).textSelection(.enabled).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            VStack { Spacer(); Text(loadError).foregroundStyle(.red); Spacer() }
                .frame(maxWidth: .infinity)
        } else if mode == .text {
            CodeTextView(text: text, generation: textGeneration, isEditable: false, zoom: $zoom,
                         findTrigger: appModel.sourceViewerFindToken, initialFind: request.findText)
        } else {
            HexDumpView(buffer: buffer, highlight: currentMatch.map { matches[$0] }, editing: editing)
        }
    }

    /// Decodes a text preview slice, trimming an incomplete trailing UTF-8 sequence when truncated at the byte cap.
    nonisolated static func decodePreviewText(_ data: Data, truncated: Bool) -> String {
        let utf8Candidate = truncated ? TextFileClassifier.trimmingIncompleteTrailingUTF8(data) : data
        if let decoded = String(data: utf8Candidate, encoding: .utf8) {
            return decoded
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Loads the text mode's content (at most `maxTextBytes`); a read error sets `loadError`.
    private func loadText() {
        do {
            let isRegular = (try? buffer.resolvedURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            guard isRegular else {
                throw FileOperationError(message: String(localized: "Not a regular file"))
            }
            let handle = try FileHandle(forReadingFrom: buffer.resolvedURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maxTextBytes) ?? Data()
            // Encoding-tolerant: UTF-8 if the bytes decode (trimming a split trailing
            // sequence when truncated at maxTextBytes), otherwise Latin-1, which maps
            // every byte to one character and never fails.
            text = Self.decodePreviewText(data, truncated: data.count == Self.maxTextBytes)
            textGeneration += 1
            updateNote()
        } catch {
            loadError = String(localized: "Could not read file: \(error.localizedDescription)")
        }
    }

    private func updateNote() {
        if buffer.interruptedWrite != nil {
            note = String(localized: "Write interrupted — check the file")
            return
        }
        // The real file's size, not the link's (`attributesOfItem` does not follow links).
        let attrs = try? FileManager.default.attributesOfItem(atPath: buffer.resolvedURL.path)
        let size = attrs?[.size] as? Int
        if mode == .text, let size, size > Self.maxTextBytes {
            note = String(localized: "first 8 MiB only")
        } else if let size {
            note = ByteCountFormatter.fileSize(Int64(size))
        } else {
            note = nil
        }
    }
}
