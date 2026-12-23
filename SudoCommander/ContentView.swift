import SwiftUI
import AppKit
import Combine
import PDFKit

/// The main window's content: two file panels, the function-key bar and the status line.
///
/// It also hosts the operation banner, the onboarding overlay, the invisible
/// `KeyEventCatcher` and all viewer and dialog sheets.
struct ContentView: View {
    @EnvironmentObject private var appModel: AppViewModel
    @EnvironmentObject private var copilot: CopilotSession

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                CopilotWorkspace { filePanels }
                Divider()
                FunctionKeyBar()
                    .environmentObject(appModel)
                    .onboardingAnchor(.functionBar)
                statusBar
            }
            // Floating progress banner while a file operation runs. It sits
            // above the panels and is not modal: the UI stays usable, except
            // for actions that would interfere with the running operation.
            if case .running(let kind, _, let total, _, let bytesDone, let bytesTotal, let destinationName, let startedAt) = appModel.operationState {
                OperationProgressBanner(
                    kind: kind,
                    totalItems: total,
                    destinationName: destinationName,
                    bytesDone: bytesDone,
                    bytesTotal: bytesTotal,
                    startedAt: startedAt,
                    onCancel: { appModel.cancelCurrentOperation() }
                )
                .padding(.top, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(1)
            }
        }
        .overlayPreferenceValue(OnboardingAnchorKey.self) { anchors in
            GeometryReader { proxy in
                if let step = appModel.onboardingStepIndex {
                    OnboardingOverlay(
                        stepIndex: step,
                        rects: anchors.mapValues { proxy[$0] },
                        onNext: { appModel.onboardingNext() },
                        onBack: { appModel.onboardingBack() },
                        onSkip: { appModel.finishOnboarding() }
                    )
                    .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: appModel.onboardingStepIndex)
        .animation(.easeInOut(duration: 0.18), value: isOperationRunning)
        .background(
            ZStack {
                KeyEventCatcher(focusToken: appModel.commanderFocusToken) { key in
                    appModel.handleKey(key)
                }
                WindowTitleSetter(title: "SudoCommander \(appModel.versionLabel)")
            }
            .frame(width: 0, height: 0)
        )
        .sheet(isPresented: $appModel.showHelp) {
            HelpView()
        }
        .sheet(item: $appModel.feedbackTopic) { topic in
            FeedbackSheet(topic: topic)
        }
        .sheet(item: $appModel.sourceViewerRequest) { request in
            SourceCodeView(request: request)
        }
        .sheet(item: $appModel.richDocViewerRequest) { request in
            RichDocView(request: request)
        }
        .sheet(item: $appModel.pdfViewerRequest) { request in
            PDFViewerView(request: request)
        }
        .sheet(item: $appModel.inspectorRequest) { request in
            FileInspectorView(request: request)
                .onDisappear {
                    // Remote inspection downloads a temp copy -- clean it up
                    // when the sheet closes.
                    if let dir = request.tempDirectory {
                        try? FileManager.default.removeItem(at: dir)
                    }
                }
        }
        .sheet(item: $appModel.connectServerRequest) { request in
            ConnectServerSheet(request: request)
                .environmentObject(appModel)
        }
        .sheet(item: $appModel.syncRequest) { session in
            SyncSheetView(session: session, onClose: { appModel.syncRequest = nil })
        }
        .sheet(item: $appModel.copilotRenameRequest) { request in
            CopilotRenameView(request: request)
                .environmentObject(appModel)
        }
        .sheet(item: $appModel.copilotAnalysis, onDismiss: copilot.resumeAfterAnalysis) { analysis in
            CopilotInventoryView(analysis: analysis)
                .interactiveDismissDisabled()
        }
    }

    private var filePanels: some View {
        let minimum = copilot.isOpen ? CopilotLayout.minimumPanelWidth : 600
        return HSplitView {
            FilePanelView(side: .left, viewModel: appModel.left)
                .environmentObject(appModel)
                .frame(minWidth: minimum)
                // A sibling anchor keeps all the nested onboarding anchors.
                .background(Color.clear.onboardingAnchor(.leftPanel))
            FilePanelView(side: .right, viewModel: appModel.right)
                .environmentObject(appModel)
                .frame(minWidth: minimum)
        }
    }

    private var isOperationRunning: Bool {
        if case .running = appModel.operationState { return true }
        return false
    }

    private var statusBar: some View {
        HStack {
            Text(appModel.statusMessage)
                .lineLimit(1)
            Spacer()
            if let update = appModel.updateChecker.availableUpdate {
                updateBanner(for: update)
            }
            // Version and copyright live in the window title and the
            // standard About panel.
            Text("Tab switches panel · Space selects · ⌘⇧. hidden")
                .foregroundStyle(Color.themeInfoText)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    /// Status-line hint that a newer SudoCommander release is on GitHub.
    ///
    /// "Download" opens the release's DMG link (fallback: the release page) in
    /// the default browser. "Download" and the small ✕ button both hide the
    /// hint until the next launch, when `UpdateChecker.checkAtStartup()` runs again.
    private func updateBanner(for update: UpdateChecker.AvailableUpdate) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.tint)
            Text("New version available: v\(update.version)")
            Button("Download") { appModel.updateChecker.openReleasePage() }
                .controlSize(.small)
                .buttonStyle(.link)
            Button {
                appModel.updateChecker.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .help("Dismiss hint")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Floating banner for a running file operation, styled after the Finder's copy window.
///
/// It shows a large icon, a header (action, item count, destination), a
/// linear progress bar and a detail line ("380.8 MB of 965.9 MB · less than
/// a minute"). It shows no current file path: with many small files that
/// path would change too fast to read.
struct OperationProgressBanner: View {
    let kind: AppViewModel.OperationKind
    let totalItems: Int             // Top-level items (file pairs for a comparison)
    let destinationName: String?    // Target folder name (or "Trash"), nil → no "to …"
    let bytesDone: Int64
    let bytesTotal: Int64?
    let startedAt: Date             // Wall-clock start for ETA
    let onCancel: () -> Void

    /// Ticks once per second, so the ETA updates even without new byte progress
    /// (e.g. while an APFS clone runs).
    @State private var etaTick: Date = .init()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: iconName)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(headerText)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let bytesTotal, bytesTotal > 0 {
                    ProgressView(
                        value: min(Double(bytesDone), Double(bytesTotal)),
                        total: Double(bytesTotal)
                    )
                    .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityLabel(detailText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")
            .accessibilityLabel("Cancel")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 480)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
        .onReceive(timer) { etaTick = $0 }
    }

    // MARK: - Texts

    /// Header, e.g. "Copy of 10 items to “SSK Drive”", or "Copy of 10 items" without a destination.
    ///
    /// A directory comparison shows "Directory comparison · N file pairs" instead.
    private var headerText: String {
        if kind == .compare {
            return totalItems > 0
                ? String(localized: "Directory comparison · \(totalItems) file pairs")
                : String(localized: "Directory comparison running …")
        }
        let verb = actionVerb
        // Each phrase is one catalog key with placeholders ("%@ of %lld items",
        // "%@ to “%@”"), so translators can reorder the parts. Concatenated
        // fragments would force the English word order.
        let countPart: String
        if totalItems == 1 {
            countPart = String(localized: "\(verb) of 1 item")
        } else if totalItems > 0 {
            countPart = String(localized: "\(verb) of \(totalItems) items")
        } else {
            countPart = verb
        }
        if let destinationName, !destinationName.isEmpty {
            return String(localized: "\(countPart) to “\(destinationName)”")
        }
        return countPart
    }

    /// Detail line, e.g. "380.8 MB of 965.9 MB · less than a minute".
    ///
    /// It stays empty while the byte total is unknown (e.g. move, trash). The
    /// progress bar is indeterminate then.
    private var detailText: String {
        var parts: [String] = []
        if let bytesPart {
            parts.append(bytesPart)
        }
        if let etaPart {
            parts.append(etaPart)
        }
        return parts.joined(separator: " · ")
    }

    private var bytesPart: String? {
        guard let bytesTotal, bytesTotal > 0 else { return nil }
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        fmt.countStyle = .file
        fmt.allowsNonnumericFormatting = false
        let done = fmt.string(fromByteCount: bytesDone)
        let total = fmt.string(fromByteCount: bytesTotal)
        return String(localized: "\(done) of \(total)")
    }

    private var etaPart: String? {
        _ = etaTick   // forces a re-render on every timer tick
        guard let bytesTotal, bytesTotal > 0, bytesDone > 0 else { return nil }
        let elapsed = Date().timeIntervalSince(startedAt)
        // No ETA during the first 0.6 s: the speed estimate is still unreliable.
        guard elapsed > 0.6 else { return nil }
        let speed = Double(bytesDone) / elapsed             // bytes/s
        let remaining = Double(bytesTotal - bytesDone)
        guard remaining > 0, speed > 0 else { return nil }
        let etaSec = remaining / speed
        return Self.formatETA(seconds: etaSec)
    }

    static func formatETA(seconds: Double) -> String {
        if seconds < 60 { return String(localized: "less than a minute") }
        if seconds < 120 { return String(localized: "about a minute") }
        if seconds < 3600 { return String(localized: "about \(Int(seconds / 60)) minutes") }
        if seconds < 7200 { return String(localized: "about an hour") }
        return String(localized: "about \(Int(seconds / 3600)) hours")
    }

    private var iconName: String { kind.iconSystemName }

    private var actionVerb: String { kind.localizedVerb }
}

/// Sets the window title and the minimum window size (1280 × 680).
///
/// It also enlarges a smaller window to that size and keeps its top edge in
/// place. Both run asynchronously after every update, once the view has a window.
private struct WindowTitleSetter: NSViewRepresentable {
    let title: String
    private let minimumWindowSize = NSSize(width: 1280, height: 680)

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            configure(window: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(window: nsView.window)
        }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        window.title = title
        window.minSize = minimumWindowSize

        var frame = window.frame
        let targetWidth = max(frame.width, minimumWindowSize.width)
        let targetHeight = max(frame.height, minimumWindowSize.height)
        guard targetWidth != frame.width || targetHeight != frame.height else { return }

        let maxY = frame.maxY
        frame.size = NSSize(width: targetWidth, height: targetHeight)
        frame.origin.y = maxY - targetHeight
        window.setFrame(frame, display: true, animate: false)
    }
}

/// Keyboard and mouse help (F1): the shortcut groups of `groups` in a scrollable sheet.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts & Mouse")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Self.groups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(LocalizedStringKey(group.title))
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            ForEach(group.rows, id: \.keys) { row in
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    // "\\" is shown as the current layout prints that
                                    // key ("#" on German keyboards), as the menu does.
                                    Text(LocalizedStringKey(KeyboardLayout.display(row.keys)))
                                        .font(.system(.callout, design: .monospaced))
                                        .frame(width: 152, alignment: .leading)
                                    Text(LocalizedStringKey(row.action))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 500, height: 600)
    }

    struct ShortcutGroup {
        let title: String
        let rows: [ShortcutRow]
    }

    struct ShortcutRow {
        let keys: String
        let action: String
    }

    /// The help's rows; internal for the tests that keep it in step with the menus.
    static let groups: [ShortcutGroup] = [
        ShortcutGroup(title: "Navigation", rows: [
            ShortcutRow(keys: "↑ ↓", action: "Move cursor"),
            ShortcutRow(keys: "← / →", action: "Move cursor (tile view)"),
            ShortcutRow(keys: "Page ↑ / ↓", action: "Scroll page by page"),
            ShortcutRow(keys: "Home / End", action: "To start / end of list"),
            ShortcutRow(keys: "⌘↓", action: "Jump to end of list"),
            ShortcutRow(keys: "⌘↑ / ⌫", action: "Up one folder level"),
            ShortcutRow(keys: "⌘⌫", action: "Move to Trash; delete permanently where there is no Trash (after a warning)"),
            ShortcutRow(keys: "⌘← / ⌘→", action: "Back / Forward in history"),
            ShortcutRow(keys: "Enter", action: "Open folder / launch file"),
            ShortcutRow(keys: "Tab", action: "Switch active panel"),
            ShortcutRow(keys: "⌘⇧P", action: "Mirror path to other panel"),
            ShortcutRow(keys: "a–z, 0–9",
                        action: "Jump to the first name starting with the typed characters (+ - * continue a name already begun)")
        ]),
        ShortcutGroup(title: "Copilot", rows: [
            ShortcutRow(keys: "⌃⇧P", action: "Show or hide Copilot"),
            ShortcutRow(keys: "⌘↩", action: "Run the displayed action from the Copilot input"),
            ShortcutRow(keys: "Esc", action: "Return from Copilot to the file panels")
        ]),
        ShortcutGroup(title: "Selection & Marking", rows: [
            ShortcutRow(keys: "Space", action: "Toggle mark at cursor and move down one row"),
            ShortcutRow(keys: "⌘A", action: "Select all / deselect"),
            ShortcutRow(keys: "Esc", action: "Cancel running operation · reset jump display, search or selection"),
            ShortcutRow(keys: "Click", action: "Set cursor"),
            ShortcutRow(keys: "⌘ Click", action: "Mark/unmark single row"),
            ShortcutRow(keys: "⇧ Click", action: "Mark range"),
            ShortcutRow(keys: "+", action: "Select by pattern, e.g. *.pdf; several with “;”, folders with a trailing “/”"),
            ShortcutRow(keys: "-", action: "Deselect by pattern"),
            ShortcutRow(keys: "*", action: "Invert selection of files (folders stay as they are)"),
            ShortcutRow(keys: "⌥+", action: "Select all files with the extension of the file under the cursor"),
            ShortcutRow(keys: "Menu ▸ Selection", action: "The marking commands (+ − * ⌥+) are also in the “Selection” menu")
        ]),
        ShortcutGroup(title: "Edit", rows: [
            ShortcutRow(keys: "⌘C", action: "Copy"),
            ShortcutRow(keys: "⌘X", action: "Cut"),
            ShortcutRow(keys: "⌘V", action: "Paste"),
            ShortcutRow(keys: "⌘D", action: "Duplicate")
        ]),
        ShortcutGroup(title: "File Operations", rows: [
            ShortcutRow(keys: "F3 / ⌘3", action: "View (built-in viewer or Quick Look)"),
            ShortcutRow(keys: "⇧F3", action: "Hex/Text view (read header & bytes)"),
            ShortcutRow(keys: "⇧F3 ▸ Edit", action: "Overwrite bytes in the hex view; ⌘Z undo, ⌘S save (backup .bak)"),
            ShortcutRow(keys: "F4 / ⌘4", action: "Edit / open with default app"),
            ShortcutRow(keys: "F5 / ⌘5", action: "Copy to opposite panel"),
            ShortcutRow(keys: "F6 / ⌘6", action: "Move / Rename"),
            ShortcutRow(keys: "F2", action: "Rename the marked item, or the item under the cursor if nothing is marked"),
            ShortcutRow(keys: "F7 / ⌘7", action: "New Folder"),
            ShortcutRow(keys: "File ▸ New File", action: "Create a new file from a template"),
            ShortcutRow(keys: "F8 / ⌘8", action: "Move to Trash; delete permanently where there is no Trash (after a warning)"),
            ShortcutRow(keys: "Menu / Right-click", action: "Compress (ZIP) / Extract to opposite panel"),
            ShortcutRow(keys: "File ▸ SHA-256", action: "Compute the SHA-256 checksum, copy it, verify against an expected value"),
            ShortcutRow(keys: "File ▸ Link", action: "Symbolic link or alias to the selection in the opposite panel"),
            ShortcutRow(keys: "F10 / ⌘0", action: "Quit")
        ]),
        ShortcutGroup(title: "Places, Servers, Compare & Sync", rows: [
            ShortcutRow(keys: "⌥F1 / ⌥F2", action: "Open Places menu (left / right panel)"),
            ShortcutRow(keys: "⌘K", action: "Connect to Server / Network Drive"),
            ShortcutRow(keys: "⌘\\", action: "Compare Directories"),
            ShortcutRow(keys: "⌘⇧\\", action: "Compare Directories (Verify Content)"),
            ShortcutRow(keys: "⌘⌥\\", action: "Synchronize Directories")
        ]),
        ShortcutGroup(title: "Search, View & Tabs", rows: [
            ShortcutRow(keys: "⌘F", action: "Focus search field"),
            ShortcutRow(keys: "⌥F7", action: "Search file contents: switches the search field to “Content” (UTF-8/16, ANSI, Office, PDF)"),
            ShortcutRow(keys: "Aa / document", action: "Button next to the search field: search file names / file contents"),
            ShortcutRow(keys: "Folder / list", action: "Button next to the search field: this folder only / all subfolders"),
            ShortcutRow(keys: "F3 / F4 (hit)", action: "Opens at the found text: find bar, first match marked, ⌘G next"),
            ShortcutRow(keys: "⌘F (viewer)", action: "Find in the open viewer; hex view: text or bytes (4D 5A), ↩ next match"),
            ShortcutRow(keys: "⌘R", action: "Reload Active Panel"),
            ShortcutRow(keys: "⌘⇧G", action: "Go to Folder … (edit the path in the title bar)"),
            ShortcutRow(keys: "⌘T / ⌘W", action: "Open / close tab"),
            ShortcutRow(keys: "⌘⇧W", action: "Close Window"),
            ShortcutRow(keys: "⌄ (tab bar)", action: "List all tabs when not all fit into the bar"),
            ShortcutRow(keys: "↑↓ / column header", action: "Sort by name, date, kind, or size; choose again to reverse"),
            ShortcutRow(keys: "⌘I", action: "Reveal in Finder"),
            ShortcutRow(keys: "⌘⇧T", action: "Open Terminal in current folder"),
            ShortcutRow(keys: "⌘⇧.", action: "Show/hide hidden files"),
            ShortcutRow(keys: "Menu ▸ Appearance", action: "Light, dark, or the system setting"),
            ShortcutRow(keys: "F1", action: "Show this help (⌘? opens the Help menu)")
        ]),
        ShortcutGroup(title: "Mouse", rows: [
            ShortcutRow(keys: "Drag", action: "Copy files to the other panel or onto a folder row"),
            ShortcutRow(keys: "⌘ Drag", action: "Move files instead of copying")
        ])
    ]
}

/// Describes a request to open the built-in source viewer/editor.
struct SourceViewerRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// `false` for F3 (read-only view), `true` for F4 (editable, with save).
    let editable: Bool
    /// Only a verified remote edit carries authority to write back. `url` points to its local temp copy.
    var remoteBinding: RemoteEditorBinding?
    var remoteDestination: URL? { remoteBinding?.selectedURL }
    var displayName: String?
    var readOnlyReason: String?
    /// For a remote file: the temporary folder of the local copy.
    ///
    /// The viewer deletes it when it closes, so no temporary copy is left behind.
    var tempDirectory: URL? = nil
    /// Opened from a content search: the viewer shows its find bar with this
    /// text and selects the first match (see `ViewerFind`).
    var findText: String?

    /// Losing a remote binding freezes the draft, without discarding its selectable text.
    func allowsEditing(with current: RemoteEditorBinding?) -> Bool {
        editable && (tempDirectory == nil || current != nil)
    }

    #if DEBUG
    /// Host the real editor without sending a test warning to the app's key window.
    @MainActor
    func editorForTesting(loaded: @escaping @MainActor (SourceEditorHandle, @escaping () -> Task<Void, Never>?) -> Void,
                          present: @escaping @MainActor (NSAlert, NSWindow?) async -> NSApplication.ModalResponse) -> some View {
        var editor = SourceCodeView(request: self)
        editor.onLoad = loaded
        editor.presentWarning = present
        return editor
    }
    #endif
}

/// Built-in viewer and editor for text-like files (F3 views, F4 edits).
///
/// It shows the raw text in a monospaced font, so HTML shows its code, not a
/// rendered page. Saving keeps the file's original text encoding and line endings.
private struct SourceCodeView: View {
    let request: SourceViewerRequest
    @State private var activeBinding: RemoteEditorBinding?
    #if DEBUG
    var onLoad: (@MainActor (SourceEditorHandle, @escaping () -> Task<Void, Never>?) -> Void)?
    var presentWarning: (@MainActor (NSAlert, NSWindow?) async -> NSApplication.ModalResponse)?
    #endif

    init(request: SourceViewerRequest) {
        self.request = request
        _activeBinding = State(initialValue: request.remoteBinding)
    }
    @EnvironmentObject private var appModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var content = ""
    /// Bumped when `content` is (re)loaded — the text view applies the text
    /// only then, never by comparing whole strings on every render.
    @State private var contentGeneration = 0
    @State private var loadError: String?
    @State private var note: String?
    @State private var savedNote: String?
    @State private var usedEncoding: String.Encoding = .utf8
    /// Owns the dirty state and reads the text back from the text view.
    @StateObject private var handle = SourceEditorHandle()
    /// Whether the file used CRLF (`\r\n`) line endings.
    ///
    /// Editing normalizes all line endings to LF. Saving restores CRLF, so
    /// Windows files are not silently converted to LF.
    @State private var originalUsedCRLF = false
    /// Whether a remote upload is running.
    ///
    /// It disables "Save" (and ⌘S), so two uploads of the same file cannot
    /// overlap or arrive out of order.
    @State private var isUploading = false
    @State private var zoom: CGFloat = 1.0
    /// Shows the close confirmation for unsaved changes.
    @State private var showCloseConfirm = false

    /// Editor content differs from the loaded or saved state (edit mode only).
    private var isDirty: Bool { request.editable && handle.isDirty }
    private var canEdit: Bool { request.allowsEditing(with: activeBinding) }
    /// A successful save describes only the saved revision. Keep warnings
    /// and upload progress visible even when the editor has newer changes.
    private var editorStatus: String? {
        note ?? (isDirty ? String(localized: "Unsaved Changes") : savedNote)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(request.displayName ?? request.url.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let editorStatus {
                    Text(editorStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if loadError == nil {
                    Button {
                        appModel.requestSourceViewerFind()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Find (⌘F)")
                    .help("Find (⌘F)")
                    ZoomControls(zoom: $zoom, resetToken: appModel.viewerZoomResetToken)
                }
                if request.editable {
                    Button("Save") { save() }
                        .keyboardShortcut("s", modifiers: [.command])
                        .disabled(loadError != nil || handle.saveID != nil || !canEdit)
                }
                Button("Done") {
                    if isDirty { showCloseConfirm = true } else { dismiss() }
                }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isUploading)
            }
            .padding(12)
            Divider()
            if let loadError {
                VStack {
                    Spacer()
                    Text(loadError).foregroundStyle(.red)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                CodeTextView(text: content, generation: contentGeneration, isEditable: canEdit,
                             zoom: $zoom, findTrigger: appModel.sourceViewerFindToken,
                             initialFind: request.findText, handle: request.editable ? handle : nil)
                if request.remoteBinding != nil, activeBinding == nil, isDirty {
                    Text("This draft is read-only. Select and copy any text you need before closing.")
                        .font(.callout).padding(8)
                }
            }
        }
        .frame(width: 760, height: 560)
        .onAppear(perform: load)
        .onChange(of: handle.isDirty) { _, dirty in
            // Only track in editor mode — the pure viewer can't produce a
            // dirty state.
            guard request.editable else { return }
            appModel.setSourceViewerDirty(dirty)
        }
        .onDisappear {
            handle.invalidateSaves()
            // The sheet is closing: always reset the dirty state, so a later
            // F10 (Quit) is not blocked by it.
            appModel.setSourceViewerDirty(false)
            // Clean up the temporary remote copy. Safe because the upload uses
            // its own snapshot and no longer depends on this file.
            if let dir = request.tempDirectory {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        // The sheet must not close without the unsaved-changes question, so
        // interactive dismissal is disabled while dirty.
        .interactiveDismissDisabled(isDirty || isUploading)
        .confirmationDialog("Unsaved Changes",
                            isPresented: $showCloseConfirm, titleVisibility: .visible) {
            Button("Save") {
                // Closes once a local save succeeded. A remote upload runs
                // asynchronously (`isUploading`) and leaves the editor open.
                save(thenClose: true)
            }
            .disabled(handle.saveID != nil || !canEdit)
            Button("Discard", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The file “\(request.url.lastPathComponent)” has been modified. Save before closing?")
        }
    }

    private func load() {
        if let message = SourceEditorPolicy.sizeWarning(for: request.url) {
            loadError = message
            return
        }

        var encoding: String.Encoding = .utf8
        if let text = try? String(contentsOf: request.url, usedEncoding: &encoding) {
            content = text
            usedEncoding = encoding
        } else if let text = try? String(contentsOf: request.url, encoding: .utf8) {
            content = text
            usedEncoding = .utf8
        } else if let data = try? Data(contentsOf: request.url),
                  let text = String(data: data, encoding: .isoLatin1) {
            content = text
            usedEncoding = .isoLatin1
        } else {
            loadError = String(localized: "The file could not be read.")
            return
        }
        handle.recordLocalRevision(modificationDate())
        // Normalize CRLF and lone CR to LF for editing (see `originalUsedCRLF`).
        originalUsedCRLF = content.contains("\r\n")
        content = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        contentGeneration += 1
        appModel.setSourceViewerDirty(false)
        if let reason = request.readOnlyReason { note = reason }
        else if request.editable, request.remoteBinding == nil, SourceEditorPolicy.isReadOnly(request.url) {
            note = String(localized: "Read-only file")
        }
        #if DEBUG
        onLoad?(handle) { save() }
        #endif
    }

    @discardableResult
    private func save(thenClose: Bool = false) -> Task<Void, Never>? {
        guard canEdit, let id = handle.beginSave() else { return nil }
        return Task { @MainActor in
            // The read-only question first: the stale check stats the file
            // right before the write, so a change made while a prompt was
            // open is still caught.
            guard handle.saveID == id else { return }
            guard await confirmReadOnlyOverwrite(), handle.saveID == id, await confirmStaleOverwrite(), handle.saveID == id else {
                guard handle.saveID == id else { return }
                handle.finishSave(id)
                note = String(localized: "Save cancelled")
                return
            }
            performSave(id: id)
            if thenClose, !isUploading, !handle.isDirty { dismiss() }
        }
    }

    /// Asks before overwriting changes another program made since the file was loaded.
    ///
    /// - Returns: `true` if saving may proceed.
    private func confirmStaleOverwrite() async -> Bool {
        guard handle.localCopyChanged(modificationDate()) else {
            return true
        }
        return await confirmEditorOverwrite(
            title: String(localized: "File was modified in the meantime"),
            message: String(localized: "\(request.url.lastPathComponent) has been modified by another program since it was opened. Overwrite it with your version anyway?"),
            confirmTitle: String(localized: "Overwrite"))
    }

    private func confirmEditorOverwrite(title: String, message: String, confirmTitle: String) async -> Bool {
        // The editor is itself a sheet. A warning on the main window would
        // stay in AppKit's queue until the user closed the editor.
        guard let parent = handle.textView?.window else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        #if DEBUG
        if let presentWarning { return await presentWarning(alert, parent) == .alertFirstButtonReturn }
        #endif
        return await AppViewModel.presentSheetAlert(alert, on: parent) == .alertFirstButtonReturn
    }

    /// Asks before saving over a read-only file.
    ///
    /// The editor opens read-only files, but writing one must be a decision,
    /// not a side effect of ⌘S. The hex editor refuses such files instead.
    ///
    /// - Returns: `true` if saving may proceed.
    private func confirmReadOnlyOverwrite() async -> Bool {
        guard request.remoteDestination == nil, SourceEditorPolicy.isReadOnly(request.url) else { return true }
        let name = request.url.lastPathComponent
        return await confirmEditorOverwrite(
            title: String(localized: "“\(name)” is read-only — save anyway?"),
            message: String(localized: "The file's permissions do not allow writing. Saving replaces its contents anyway; the permissions stay as they are."),
            confirmTitle: String(localized: "Save Anyway"))
    }

    private func performSave(id: UUID) {
        guard handle.saveID == id else { return }
        // The text lives in the text view while editing; read it once.
        let content = handle.currentText
        // Normalize all line endings to LF first (pasted text too), then
        // restore CRLF if the original used it (see `originalUsedCRLF`).
        // This prevents "\r\r\n" and mixed endings.
        let lf = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let toWrite = originalUsedCRLF
            ? lf.replacingOccurrences(of: "\n", with: "\r\n")
            : lf
        let encoded = SourceEditorPolicy.encodeForSave(toWrite, preferredEncoding: usedEncoding)
        do {
            try encoded.data.write(to: request.url, options: .atomic)
            usedEncoding = encoded.encoding
            // This was our own local write, whether a subsequent upload succeeds or fails.
            handle.recordLocalRevision(modificationDate())
        } catch {
            handle.finishSave(id)
            note = String(localized: "Error while saving: \(error.localizedDescription)")
            return
        }
        if let binding = activeBinding {
            // Remote file: local temp copy was written → upload back to the
            // server. Do NOT clear the dirty state up front — only once the
            // upload is confirmed. If it fails, the file stays "modified",
            // so F10 warns and the user can try again.
            let savedContent = content
            note = String(localized: "Uploading to server …")
            isUploading = true
            appModel.uploadEditedRemoteFile(localTemp: request.url, binding: binding) { success, message, next in
                guard handle.saveID == id else { return }
                handle.finishSave(id)
                isUploading = false
                activeBinding = next
                if success {
                    handle.didSave(savedContent)
                    savedNote = message
                    note = nil
                } else {
                    note = message
                }
            }
        } else {
            handle.finishSave(id)
            handle.didSave(content)
            savedNote = String(localized: "Saved")
            note = nil
            // The panels showing this folder keep the old size and date otherwise.
            appModel.reloadPanels(showing: request.url.deletingLastPathComponent())
        }
    }

    private func modificationDate() -> Date? {
        // FileManager stats the file fresh on every call; URL.resourceValues
        // can return a value cached at directory-listing time.
        (try? FileManager.default.attributesOfItem(atPath: request.url.path))?[.modificationDate] as? Date
    }
}

/// Monospaced text view backed by `NSTextView`, for the source viewer and the inspector's text mode.
///
/// It handles large files, scrolling and selection robustly. It is editable,
/// or read-only but still selectable.
struct CodeTextView: NSViewRepresentable {
    /// The text to show; the view applies it only when `generation` changes.
    ///
    /// Comparing the view's text with `text` on every render costs seconds per
    /// keystroke in a 4 MB file.
    let text: String
    var generation: Int = 0
    let isEditable: Bool
    @Binding var zoom: CGFloat
    /// Changes when the user requests the find bar (⌘F or the toolbar button).
    ///
    /// `updateNSView` compares it with the coordinator's last seen value.
    var findTrigger: Int = 0
    /// Content-search term to reveal once the text has loaded (see `ViewerFind`).
    var initialFind: String?
    /// Editor mode: receives the text view and its change notifications.
    var handle: SourceEditorHandle?

    /// Creates the scroll view around a `ViewerTextView`.
    ///
    /// The literal text view keeps the macOS double-space period out of the saved file.
    static func makeScrollView() -> NSScrollView {
        ViewerTextView.scrollableTextView()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = Self.makeScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        ViewerZoom.configure(scrollView, initial: zoom, coordinator: context.coordinator)
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = isEditable
            textView.isSelectable = true
            textView.isRichText = false
            textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.isAutomaticDashSubstitutionEnabled = false
            textView.isAutomaticTextReplacementEnabled = false
            textView.isAutomaticSpellingCorrectionEnabled = false
            textView.isGrammarCheckingEnabled = false
            textView.allowsUndo = true
            // Native macOS find bar (Cmd-F): incremental search; in edit
            // mode the bar's magnifier menu also offers find & replace.
            textView.usesFindBar = true
            textView.isIncrementalSearchingEnabled = true
            textView.textContainerInset = NSSize(width: 6, height: 8)
            textView.string = text
            textView.delegate = context.coordinator
            context.coordinator.appliedGeneration = generation
            context.coordinator.handle = handle
            handle?.attach(textView, text: text)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.zoom = $zoom   // keep the binding current
        context.coordinator.handle = handle
        if context.coordinator.appliedGeneration != generation {
            context.coordinator.appliedGeneration = generation
            textView.string = text
            handle?.attach(textView, text: text)
        }
        textView.isEditable = isEditable
        ViewerZoom.apply(zoom, to: scrollView, coordinator: context.coordinator)
        if context.coordinator.lastFindToken != findTrigger {
            context.coordinator.lastFindToken = findTrigger
            ViewerFind.showFindBar(in: textView)
        }
        // Opened from a content search: once, after the text has loaded and the
        // view is in a window, show the find bar at the first match.
        if let term = initialFind, !context.coordinator.didRevealInitialFind, !text.isEmpty {
            context.coordinator.didRevealInitialFind = true
            DispatchQueue.main.async { ViewerFind.reveal(term, in: textView) }
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(zoom: $zoom)
        // Start at the current token: it lives in the app model across
        // viewers. Starting at 0 would open the find bar in every viewer
        // after the first ⌘F.
        coordinator.lastFindToken = findTrigger
        return coordinator
    }

    /// Text-view delegate; also holds the find, text-generation and zoom state.
    final class Coordinator: NSObject, NSTextViewDelegate, ViewerZoomSyncing {
        var zoom: Binding<CGFloat>
        /// Last processed find token; starts at the trigger value (see `makeCoordinator()`).
        var lastFindToken = 0
        var didRevealInitialFind = false
        /// Generation of the text last pushed into the text view.
        var appliedGeneration = 0
        var handle: SourceEditorHandle?
        weak var zoomScrollView: NSScrollView?
        var zoomObservers: [NSObjectProtocol] = []
        var isLiveMagnifying = false

        init(zoom: Binding<CGFloat>) {
            self.zoom = zoom
        }

        deinit { ViewerZoom.removeObservers(from: self) }

        func textDidChange(_ notification: Notification) {
            handle?.textDidChange()
        }
    }
}

// MARK: - Zoom (shared by the built-in viewers)

/// A viewer coordinator that writes the trackpad pinch-zoom level back into
/// the SwiftUI `@State` (so buttons/shortcuts and pinch stay in sync).
protocol ViewerZoomSyncing: AnyObject {
    var zoom: Binding<CGFloat> { get set }
    var zoomScrollView: NSScrollView? { get set }
    var zoomObservers: [NSObjectProtocol] { get set }
    var isLiveMagnifying: Bool { get set }
}

/// Shared zoom logic (NSScrollView magnification) for the built-in viewers.
///
/// Bounds 50 %–400 %, step factor 1.25.
enum ViewerZoom {
    static let minZoom: CGFloat = 0.5
    static let maxZoom: CGFloat = 4.0
    static let step: CGFloat = 1.25

    static func clamp(_ v: CGFloat) -> CGFloat { Swift.min(maxZoom, Swift.max(minZoom, v)) }

    /// Configures magnification and the pinch observation.
    ///
    /// The coordinator holds the `@State` binding; a notification mirrors the
    /// pinch level into it. Idempotent: existing observers are removed first,
    /// because `makeNSView` can run several times for the same coordinator.
    static func configure(_ scrollView: NSScrollView,
                          initial: CGFloat,
                          coordinator: ViewerZoomSyncing) {
        scrollView.allowsMagnification = true
        scrollView.minMagnification = minZoom
        scrollView.maxMagnification = maxZoom
        scrollView.magnification = clamp(initial)
        coordinator.zoomScrollView = scrollView
        removeObservers(from: coordinator)
        let nc = NotificationCenter.default
        // Set a flag during the pinch gesture so `apply` doesn't
        // interfere (a parallel SwiftUI re-render would otherwise overwrite the
        // live magnification with the old @State value).
        let start = nc.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification,
                                   object: scrollView, queue: .main) { [weak coordinator] _ in
            coordinator?.isLiveMagnifying = true
        }
        let end = nc.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification,
                                 object: scrollView, queue: .main) { [weak coordinator] _ in
            guard let coordinator, let sv = coordinator.zoomScrollView else { return }
            coordinator.isLiveMagnifying = false
            let level = clamp(sv.magnification)
            if abs(coordinator.zoom.wrappedValue - level) > 0.001 {
                coordinator.zoom.wrappedValue = level
            }
        }
        coordinator.zoomObservers = [start, end]
    }

    static func removeObservers(from coordinator: ViewerZoomSyncing) {
        for observer in coordinator.zoomObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        coordinator.zoomObservers = []
    }

    /// Applies a `@State` zoom change (buttons, shortcuts) to the scroll view.
    ///
    /// An unchanged value triggers no re-layout, and a running pinch gesture is
    /// left alone.
    static func apply(_ zoom: CGFloat, to scrollView: NSScrollView, coordinator: ViewerZoomSyncing) {
        guard !coordinator.isLiveMagnifying else { return }
        let target = clamp(zoom)
        if abs(scrollView.magnification - target) > 0.001 {
            scrollView.magnification = target
        }
    }
}

/// Zoom control bar (−, percent/reset, +) with ⌘−/⌘0/⌘+ for the viewer headers.
struct ZoomControls: View {
    @Binding var zoom: CGFloat
    /// Incremented by the menu bar's context-sensitive ⌘0 command while a viewer sheet is open.
    var resetToken: Int = 0

    var body: some View {
        HStack(spacing: 2) {
            Button { zoom = ViewerZoom.clamp(zoom / ViewerZoom.step) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .keyboardShortcut("-", modifiers: .command)
            .accessibilityLabel("Zoom out (⌘−)")
            .help("Zoom out (⌘−)")

            Button { zoom = 1.0 } label: {
                Text("\(Int((zoom * 100).rounded())) %")
                    .font(.callout.monospacedDigit())
                    .frame(width: 48)
            }
            .help("Actual size (⌘0)")
            .keyboardShortcut("0", modifiers: .command)

            Button { zoom = ViewerZoom.clamp(zoom * ViewerZoom.step) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .keyboardShortcut("+", modifiers: .command)
            .accessibilityLabel("Zoom in (⌘+)")
            .help("Zoom in (⌘+)")
        }
        .buttonStyle(.borderless)
        .onChange(of: resetToken) { _, _ in zoom = 1.0 }
        // Layout-robust alias: ⌘= also triggers "Zoom in" (on
        // US layouts + is on Shift+=, ⌘= is the usual zoom key there).
        .background {
            Button("") { zoom = ViewerZoom.clamp(zoom * ViewerZoom.step) }
                .keyboardShortcut("=", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}
