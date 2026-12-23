import SwiftUI
import AppKit

@main
struct SudoCommanderApp: App {
    @StateObject private var appModel = AppViewModel()
    @StateObject private var copilot = CopilotSession()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var languageManager = LanguageManager.shared
    @StateObject private var appearanceManager = AppearanceManager.shared

    init() {
        // Apply the UI-language override (default: English) as early as
        // possible so the whole UI — including the menu bar — renders in the
        // chosen language.
        LanguageManager.applyAtLaunch()
        AppearanceManager.shared.applyAtLaunch()
        Self.shortenTooltipDelay(to: 0.4)
    }

    /// Shortens the system tooltip delay (about 1.5 s) to `delay` seconds.
    ///
    /// macOS exposes the delay only through the undocumented
    /// `NSToolTipManager.sharedToolTipManager` singleton, reached via KVC. The app
    /// ships outside the App Store, so this private-API use is acceptable.
    private static func shortenTooltipDelay(to delay: TimeInterval) {
        // Guard against future macOS versions: KVC on a removed or renamed key
        // raises NSUnknownKeyException, which Swift cannot catch, so the app would
        // crash before its first window. Hence responds(to:) first checks that the
        // getter (sharedToolTipManager) and the setter (setInitialToolTipDelay:)
        // exist. Without them the system delay stays, a purely cosmetic loss.
        guard let cls = NSClassFromString("NSToolTipManager") as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("sharedToolTipManager")),
              let mgr = cls.value(forKey: "sharedToolTipManager") as? NSObject,
              mgr.responds(to: NSSelectorFromString("setInitialToolTipDelay:")) else {
            return
        }
        mgr.setValue(delay, forKey: "initialToolTipDelay")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appModel)
                .environmentObject(copilot)
                .frame(minWidth: 1280, minHeight: 680)
                .onAppear {
                    // Wire the Finder service "Show in SudoCommander" to the model
                    // (only here is the @StateObject available).
                    FinderServiceProvider.shared.onShow = { [appModel] urls in
                        appModel.showInPanel(urls: urls)
                    }
                    // Guided tour on the very first launch (once).
                    appModel.startOnboardingIfFirstLaunch()
                }
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        PathBreadcrumb(
                            url: appModel.activePanelURL,
                            onNavigate: { appModel.openLocation($0) },
                            onCopyPath: { appModel.copyActivePathToPasteboard() },
                            editRequest: appModel.pathEditRequest,
                            onInvalidPath: { appModel.statusMessage = String(localized: "Invalid path or server address") }
                        )
                        .disabled(appModel.onboardingStepIndex != nil)
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        // View-mode switcher: Standard / List / Tiles.
                        // Applies to both panels at once (global, persisted).
                        ViewModeSwitcher(mode: $appModel.viewMode)
                            .disabled(appModel.viewCommandsDisabled)
                        // Sort menu for the active panel (name, date modified, kind, size)
                        // plus the column-layout actions; tile mode has no column headers.
                        SortMenu(panel: appModel.activePanel,
                                 onResetColumns: { appModel.resetColumnLayout() },
                                 onSaveAsDefault: { appModel.saveColumnLayoutAsDefault() },
                                 columnActionsEnabled: appModel.currentColumnScope != nil)
                            .disabled(appModel.viewCommandsDisabled)
                        Self.upButton(for: appModel)
                            .disabled(appModel.onboardingStepIndex != nil)
                        Self.reloadButton(for: appModel)
                            .disabled(appModel.viewCommandsDisabled)
                        Button {
                            appModel.toggleHiddenFiles()
                        } label: {
                            Image(systemName: appModel.showHidden ? "eye.fill" : "eye.slash")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(appModel.showHidden ? "Hide Hidden Files" : "Show Hidden Files")
                        .foregroundStyle(appModel.showHidden ? Color.accentColor : Color.secondary)
                        .background(
                            appModel.showHidden ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                        .help("Show/Hide Hidden Files (⌘⇧.)")
                        .disabled(appModel.viewCommandsDisabled)
                        Button {
                            appModel.panelCommand { copilot.toggle(appModel) }
                        } label: {
                            Label("Copilot", systemImage: "sparkles")
                        }
                        .help("Show or hide Copilot (⌃⇧P)")
                        .disabled(appModel.panelCommandsDisabled)
                        .overlay {
                            if OnboardingTour.highlightsCopilot(at: appModel.onboardingStepIndex) {
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
        }
        .commands {
            AppCommands(appModel: appModel, copilot: copilot, languageManager: languageManager,
                        appearanceManager: appearanceManager)
        }
    }

    static func upButton(for appModel: AppViewModel) -> some View {
        Button { appModel.activePanel.goUp() } label: { Image(systemName: "arrow.up") }
            .accessibilityLabel("Up one folder level")
            .help("Up one folder level (⌘↑)")
    }

    static func reloadButton(for appModel: AppViewModel) -> some View {
        Button { appModel.reloadActivePanel() } label: { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel("Reload Active Panel")
            .help("Reload Active Panel (⌘R)")
    }
}

/// Pure directory-completion logic for the path editor, unit-testable.
///
/// Local paths only (starting with "/" or "~"), folders only. Matching is
/// case-sensitive, so the inline suggestion shows no mixed-case artifacts.
enum PathCompletion {
    static func longestCommonPrefix(_ strings: [String]) -> String {
        guard var prefix = strings.first else { return "" }
        for s in strings.dropFirst() {
            while !s.hasPrefix(prefix) { prefix = String(prefix.dropLast()) }
            if prefix.isEmpty { return "" }
        }
        return prefix
    }

    /// Returns the gray suffix suggested for the typed path, the "ghost", or "" for none.
    ///
    /// `subdirs(dir)` returns the subfolder names of a directory and expands "~" itself.
    static func directoryGhost(forTyped typed: String,
                               subdirs: (String) -> [String]) -> String {
        // File names may arrive decomposed (NFD), typed text is usually
        // precomposed (NFC). Swift's hasPrefix and dropFirst already treat both
        // forms as equal; the NFC copies keep the suggestion in one form.
        let nfc = typed.precomposedStringWithCanonicalMapping
        guard nfc.hasPrefix("/") || nfc.hasPrefix("~") else { return "" }
        // A trailing slash (not the root) starts a new, empty component: no
        // ghost. Otherwise NSString.lastPathComponent would return the completed
        // folder name and match it against its siblings, suggesting a path that
        // does not exist.
        guard !(nfc.hasSuffix("/") && nfc != "/") else { return "" }
        let ns = nfc as NSString
        let dirPart = ns.deletingLastPathComponent
        let partial = ns.lastPathComponent
        guard !partial.isEmpty, partial != "/", partial != "~" else { return "" }
        let names = subdirs(dirPart.isEmpty ? "/" : dirPart)
            .map { $0.precomposedStringWithCanonicalMapping }
        let matches = names.filter { $0.hasPrefix(partial) }
        guard !matches.isEmpty else { return "" }
        let common = longestCommonPrefix(matches)
        guard common.count > partial.count else { return "" }
        return String(common.dropFirst(partial.count))
    }

    /// Accepts the suggestion (Tab or →) and returns the new text.
    ///
    /// Appends the ghost. If the result is exactly one complete folder name, it
    /// also appends "/", so Tab continues to the next level.
    static func accept(typed: String, subdirs: (String) -> [String]) -> String {
        let ghost = directoryGhost(forTyped: typed, subdirs: subdirs)
        // No ghost: a fully typed, unambiguous folder name still gets its "/", so
        // Tab moves on to the next level. Anything else returns the input
        // unchanged (no silent NFC rewrite).
        guard !ghost.isEmpty else { return completingSlash(typed: typed, subdirs: subdirs) ?? typed }
        let nfc = typed.precomposedStringWithCanonicalMapping
        let completedComponentNFC = ((nfc + ghost) as NSString).lastPathComponent
        let dirPart = (nfc as NSString).deletingLastPathComponent
        let rawNames = subdirs(dirPart.isEmpty ? "/" : dirPart)
        let typedDir = (typed as NSString).deletingLastPathComponent
        // How many folders have the completed name as a prefix?
        let prefixMatches = rawNames.filter {
            $0.precomposedStringWithCanonicalMapping.hasPrefix(completedComponentNFC)
        }
        // Exactly one folder has the completed name as prefix, and it matches
        // exactly: insert its raw name (the on-disk bytes) and "/" to keep tabbing.
        // The raw name also resolves on normalization-sensitive volumes (some SMB
        // and NFS shares; FAT and exFAT on macOS are insensitive).
        if prefixMatches.count == 1, let raw = prefixMatches.first,
           raw.precomposedStringWithCanonicalMapping == completedComponentNFC {
            return (typedDir as NSString).appendingPathComponent(raw) + "/"
        }
        // Ambiguous: the completed name is a folder and also a prefix of others
        // ("foo" next to "foobar"). Complete to the raw name without "/", so the
        // path does not enter the folder prematurely.
        if let exactRaw = rawNames.first(where: {
            $0.precomposedStringWithCanonicalMapping == completedComponentNFC
        }) {
            return (typedDir as NSString).appendingPathComponent(exactRaw)
        }
        // Only a common prefix of several folders: typed text plus ghost, without
        // rewriting the typed prefix.
        return typed + ghost
    }

    /// `typed` plus "/" when its last component is exactly one folder name and no
    /// other folder starts with it; `nil` otherwise.
    static func completingSlash(typed: String, subdirs: (String) -> [String]) -> String? {
        let nfc = typed.precomposedStringWithCanonicalMapping as NSString
        let partial = nfc.lastPathComponent, dirPart = nfc.deletingLastPathComponent
        guard nfc.hasPrefix("/") || nfc.hasPrefix("~"), !nfc.hasSuffix("/"), !partial.isEmpty, partial != "~",
              subdirs(dirPart.isEmpty ? "/" : dirPart).map(\.precomposedStringWithCanonicalMapping)
                .filter({ $0.hasPrefix(partial) }) == [partial] else { return nil }
        return typed + "/"
    }

    /// Returns the raw names of a directory's subfolders; the lister the app uses.
    ///
    /// Follows links to folders and expands "~". The names are deliberately not
    /// normalized: `directoryGhost` normalizes only for matching, and `accept` puts
    /// the raw name into the path, which resolves on every volume, including
    /// normalization-sensitive ones.
    static func subdirNames(ofDir dir: String) -> [String] {
        let expanded = (dir as NSString).expandingTildeInPath
        let path = expanded.isEmpty ? "/" : expanded
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        return entries.filter { name in
            var isDir: ObjCBool = false
            let full = (path as NSString).appendingPathComponent(name)
            return fm.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue
        }
    }
}

/// A text field that focuses itself and selects its content when it enters a window.
///
/// The user can type at once. `viewDidMoveToWindow()` is the reliable hook: an
/// async `makeFirstResponder` directly in `makeNSView` does not always take effect,
/// because the window may not be key yet.
final class AutoFocusTextField: NSTextField {
    private var didAutoFocus = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !didAutoFocus else { return }
        didAutoFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
            self.currentEditor()?.selectAll(nil)
        }
    }
}

/// A single-line AppKit path field with a gray inline suggestion, the "ghost" (folders only).
///
/// Tab or → accepts the suggestion, Enter commits, Esc cancels. Two text fields lie
/// on top of each other: the upper one shows the typed text, the lower one "typed +
/// ghost" in gray, so only the suffix appears gray.
struct GhostPathField: NSViewRepresentable {
    @Binding var text: String
    var onSubmit: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        let ghost = NSTextField(labelWithString: "")
        ghost.font = font
        ghost.textColor = .tertiaryLabelColor
        ghost.lineBreakMode = .byClipping
        ghost.translatesAutoresizingMaskIntoConstraints = false

        let field = AutoFocusTextField(string: text)
        field.font = font
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byClipping
        // AppKit may expose the cell itself as the editable accessibility element.
        let pathLabel = String(localized: "Path Bar")
        field.setAccessibilityLabel(pathLabel)
        field.cell?.setAccessibilityLabel(pathLabel)
        field.placeholderString = String(localized: "Path — Tab completes, Enter switches, Esc cancels")
        field.delegate = context.coordinator
        field.translatesAutoresizingMaskIntoConstraints = false

        context.coordinator.field = field
        context.coordinator.ghostField = ghost

        container.addSubview(ghost)
        container.addSubview(field)
        NSLayoutConstraint.activate([
            ghost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            ghost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ghost.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        context.coordinator.updateGhost()
        // AutoFocusTextField handles focus + select-all in viewDidMoveToWindow.
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let field = context.coordinator.field else { return }
        if field.stringValue != text { field.stringValue = text }
        context.coordinator.updateGhost()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: GhostPathField
        weak var field: NSTextField?
        weak var ghostField: NSTextField?
        private var ghost = ""
        /// Subfolder names per directory, listed off the main thread.
        ///
        /// Once a directory's listing is cached, a keystroke only filters in memory.
        /// Until then each keystroke in that directory starts another listing. The
        /// cache keeps slow directories (/Volumes, SMB) from blocking the UI.
        private var dirCache: [String: [String]] = [:]

        init(_ parent: GhostPathField) { self.parent = parent }

        /// Returns the folder of the typed last path segment, or `nil` for a non-local path (no completion).
        private func dirKey(forTyped typed: String) -> String? {
            guard typed.hasPrefix("/") || typed.hasPrefix("~") else { return nil }
            let dir = (typed as NSString).deletingLastPathComponent
            return dir.isEmpty ? "/" : dir
        }

        func updateGhost() {
            guard let field else { return }
            let typed = field.stringValue
            guard let key = dirKey(forTyped: typed) else {
                ghost = ""; ghostField?.stringValue = ""; return
            }
            if let cached = dirCache[key] {
                ghost = PathCompletion.directoryGhost(forTyped: typed, subdirs: { _ in cached })
                ghostField?.stringValue = ghost.isEmpty ? "" : typed + ghost
                return
            }
            // Directory not yet listed: no ghost NOW; load the listing off-main
            // and — if the user is still typing in the same directory —
            // supply the ghost afterward on the MainActor.
            ghost = ""; ghostField?.stringValue = ""
            Task { @MainActor [weak self] in
                let names = await Task.detached { PathCompletion.subdirNames(ofDir: key) }.value
                guard let self, let f = self.field,
                      self.dirKey(forTyped: f.stringValue) == key else { return }
                self.dirCache[key] = names
                self.updateGhost()
            }
        }

        @discardableResult
        private func acceptGhost() -> Bool {
            guard let field else { return false }
            let typed = field.stringValue
            // Accept needs the cached listing of the typed folder (filled by
            // updateGhost) → no repeated (synchronous) listing needed. Without
            // a ghost it can still add the "/" behind a complete folder name.
            guard let key = dirKey(forTyped: typed), let cached = dirCache[key] else { return false }
            let completed = PathCompletion.accept(typed: typed, subdirs: { _ in cached })
            guard completed != typed else { return false }
            field.stringValue = completed
            parent.text = completed
            field.currentEditor()?.selectedRange = NSRange(location: (completed as NSString).length, length: 0)
            updateGhost()
            return true
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            parent.text = field.stringValue
            updateGhost()
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy selector: Selector) -> Bool {
            // An active input-method composition (marked text: CJK, dead keys) takes
            // precedence: the input method handles Tab, →, Enter and Esc, so they do
            // not abort the composition.
            if textView.hasMarkedText() { return false }
            switch selector {
            case #selector(NSResponder.insertTab(_:)):
                acceptGhost()
                return true   // Never let Tab switch focus in the path editor
            case #selector(NSResponder.moveRight(_:)):
                // → accepts only when the cursor is at the end and a ghost is shown.
                let end = (textView.string as NSString).length
                if textView.selectedRange().location >= end, !ghost.isEmpty {
                    return acceptGhost()
                }
                return false
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel(); return true
            default:
                return false
            }
        }
    }
}

/// Interactive breadcrumb of the active panel's path in the window title bar.
///
/// For a selected recursive search hit it shows the hit's folder
/// (`PanelViewModel.displayedFolderURL`). Each segment is clickable (hovering
/// underlines it) and navigates the active panel there. When the path is wider
/// than the fixed toolbar width, the leading segments collapse into a "…" menu,
/// as in the Finder.
///
/// A click on the empty area right of the last segment (before the copy icon),
/// or "Go to Folder …" (⇧⌘G), switches to an editable path field:
/// - Enter: resolves the text (`resolveTargetURL(rawPath:)`) and navigates there.
///   Text that resolves to nothing flashes red and stays in edit mode.
/// - Esc: back to the segments without a change.
/// - A leading `~` is expanded; surrounding whitespace is trimmed.
struct PathBreadcrumb: View {
    let url: URL
    let onNavigate: (URL) -> Void
    let onCopyPath: () -> Void
    /// Bumped by "Go to Folder …" (⇧⌘G): opens the editor from the menu.
    var editRequest: Int = 0
    /// Signals a rejected entry without disclosing its contents in status or history.
    var onInvalidPath: (() -> Void)?

    // Explicit so the tests can build the view (the memberwise initializer
    // is file-private because of the private @State properties).
    init(url: URL, onNavigate: @escaping (URL) -> Void, onCopyPath: @escaping () -> Void, editRequest: Int = 0,
         onInvalidPath: (() -> Void)? = nil) {
        self.url = url
        self.onNavigate = onNavigate
        self.onCopyPath = onCopyPath
        self.editRequest = editRequest
        self.onInvalidPath = onInvalidPath
    }

    /// Mode flag: `false` shows the clickable segments, `true` the editable path field.
    ///
    /// It is deliberately separate from `pathText`, so the field's value is set
    /// cleanly on every reopen and no `Binding(get:set:)` initialization race can
    /// reset it to "".
    @State private var isEditing = false
    /// Content of the editor's path field.
    ///
    /// `startEditing()` sets it to the current path; then `$pathText` binds it to the field.
    @State private var pathText: String = ""
    @State private var showInvalidFeedback = false
    @State private var isGapHovering = false
    /// Unused: set to `true` around `commitEditing()` on Enter, but read nowhere.
    @State private var isCommitting = false
    /// Local mouse monitor that leaves edit mode when a click lands in the content
    /// area (panels, status bar).
    ///
    /// Nothing else ends edit mode when the focus moves to a panel's native
    /// `NSTableView`, so without the monitor a click into a panel would keep the
    /// editor open.
    @State private var outsideClickMonitor: Any?

    private static let totalWidth: CGFloat = 760
    private static let editorHeight: CGFloat = 30
    private static let horizontalInset: CGFloat = 8
    private static let copyButtonWidth: CGFloat = 30
    private static let separatorWidth: CGFloat = 16
    private static let ellipsisWidth: CGFloat = 26
    private static let segmentFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)

    /// One clickable crumb.
    ///
    /// Internal, not private, so the segment layout is testable.
    struct Segment: Identifiable {
        let title: String
        let url: URL
        /// The full URL, not the path: inside an archive the archive root
        /// (`archive://a1/`) and the real root folder (`file:///`) share the path "/".
        var id: String { url.absoluteString }
    }

    var body: some View {
        Group {
            if isEditing {
                editorBar
            } else {
                segmentsBar
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .frame(width: Self.totalWidth, height: isEditing ? Self.editorHeight : 22)
        // "Go to Folder …" (⇧⌘G): attached here, on the view that exists in
        // both modes — inside `editorBar` it would only exist while editing.
        .onChange(of: editRequest) { _, _ in
            if !isEditing { startEditing() }
        }
    }

    @ViewBuilder
    private var segmentsBar: some View {
        let layout = Self.resolveLayout(for: url)
        HStack(spacing: 0) {
            if !layout.collapsed.isEmpty {
                collapsedMenu(layout.collapsed)
                separator
            }
            ForEach(Array(layout.shown.enumerated()), id: \.element.id) { item in
                if item.offset > 0 { separator }
                SegmentButton(title: item.element.title) { onNavigate(item.element.url) }
            }
            // Clickable gap between the last segment and the copy button.
            // Click → switches into edit mode, a subtle hover highlight as an
            // affordance, so the clickability doesn't stay invisible.
            Button(action: startEditing) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(isGapHovering ? Color.primary.opacity(0.06) : .clear)
                    .frame(maxWidth: .infinity, minHeight: 18)
                    .overlay(alignment: .trailing) {
                        if isGapHovering {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.trailing, 6)
                                .transition(.opacity)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isGapHovering = $0 }
            .help("Edit path — Enter switches, Esc cancels")

            Button(action: onCopyPath) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: Self.copyButtonWidth, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy Current Path")
            .help("Copy Current Path")
        }
    }

    private var editorBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(showInvalidFeedback ? .red : .secondary)
                .accessibilityHidden(true)

            // GhostPathField handles completion, focus and select-all; the
            // outside-click monitor (`outsideClickMonitor`) ends edit mode on a
            // click into a panel.
            GhostPathField(
                text: $pathText,
                onSubmit: {
                    isCommitting = true
                    commitEditing()
                    isCommitting = false
                },
                onCancel: { cancelEditing() }
            )
            .onChange(of: pathText) { _, _ in
                // The red border disappears as soon as the user types again.
                if showInvalidFeedback { showInvalidFeedback = false }
            }
            .onAppear { installOutsideClickMonitor() }
            .onDisappear { removeOutsideClickMonitor() }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(
                    showInvalidFeedback ? Color.red : Color.primary.opacity(0.18),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Edit-mode actions

    private func startEditing() {
        // Set pathText before isEditing, so the field shows the right value on
        // its first render instead of the placeholder for one frame. A remote
        // location shows the full sftp URL, so ports, IPv6 literals and escaped
        // names round-trip.
        pathText = Self.editablePath(for: url)
        showInvalidFeedback = false
        isEditing = true
    }

    static func editablePath(for url: URL) -> String {
        if RemoteLocation.isRemote(url) { return RemoteLocation.editableAddress(for: url) }
        // Inside an archive: the archive file's path plus the internal path, as
        // shown in the status bar (the bare URL path would be just "/photos").
        return ArchiveLocation.displayPath(for: url) ?? url.path
    }

    private func cancelEditing() {
        isEditing = false
        showInvalidFeedback = false
        // Reset the hover state, otherwise the gap shows a stale
        // highlight until the mouse moves the next time.
        isGapHovering = false
    }

    /// Installs the local mouse monitor that leaves edit mode on a click in the content area.
    ///
    /// The content area is everything below the title bar and the toolbar: the
    /// panels and the status bar. Clicks on the breadcrumb or the toolbar lie
    /// outside `contentLayoutRect` and are ignored, so the user can keep placing the
    /// cursor in the field.
    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { event in
            guard isEditing, let window = event.window,
                  window.contentLayoutRect.contains(event.locationInWindow) else {
                return event
            }
            // Async, so as not to mutate state in the middle of event dispatch; the
            // event itself is passed through, so that the click in the panel also
            // sets the cursor.
            DispatchQueue.main.async { cancelEditing() }
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func commitEditing() {
        if let target = Self.resolveTargetURL(rawPath: pathText) {
            onNavigate(target)
            isEditing = false
            showInvalidFeedback = false
            isGapHovering = false
        } else {
            // Invalid: blink red briefly, stay in edit mode.
            onInvalidPath?()
            showInvalidFeedback = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                showInvalidFeedback = false
            }
        }
    }

    /// Resolves the text typed into the path editor to a navigation target.
    ///
    /// Trims whitespace and expands a leading `~`. Accepted, in this order:
    /// - an `smb://` address or a bare IPv4 address (SMB);
    /// - an existing local folder; a link to a folder resolves to the folder;
    /// - an existing file: the panel shows its folder with the cursor on it, and an
    ///   archive file opens as an archive;
    /// - a path into an archive (`archiveTarget(forPath:)`);
    /// - a UNC address `//host/share` (SMB);
    /// - an SSH address (`host:/path`, `user@host:/path`, `sftp://…`).
    ///
    /// Remote addresses are not checked for existence here.
    ///
    /// - Parameter rawPath: The text as typed.
    /// - Returns: The target URL, or `nil` if the text is empty or matches none of these forms.
    static func resolveTargetURL(rawPath: String) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Unambiguous SMB forms first: an explicit `smb://…` or a bare IPv4
        //    address. RemoteLocation would otherwise read `smb://…` as the SSH
        //    host "smb". macOS mounts the share later under /Volumes/….
        //    Strip any typed password before parsing or showing the address.
        let sanitized = RemoteLocation.strippingPassword(from: trimmed)
        if sanitized.lowercased().hasPrefix("smb://") || SMBLocation.isBareIPv4(sanitized) {
            return RemoteLocation.connectionInput(trimmed).flatMap(SMBLocation.parseInput)
        }

        // 2. Local path. "//Users/…" is a valid POSIX path too, so check it before
        //    the UNC interpretation: a real local path must win. Accepted: an
        //    existing folder or file, or a path into an archive (the display path
        //    of an archive location, see `archiveTarget(forPath:)`).
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            let target = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) {
                // An existing file is accepted as well: the panel then shows
                // its folder with the cursor on it (`AppViewModel.openLocation`);
                // an archive file opens as an archive.
                guard isDir.boolValue else {
                    return archiveTarget(forPath: expanded) ?? target
                }
                // A link to a folder navigates to the folder itself: a listing of
                // the link's own path fails (see PanelViewModel.enter()).
                if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    return target.resolvingSymlinksInPath()
                }
                return target
            }
            if let archive = archiveTarget(forPath: expanded) { return archive }
        }

        // 3. UNC "//host/share" → SMB (no local hit above).
        if trimmed.hasPrefix("//") { return RemoteLocation.connectionInput(trimmed).flatMap(SMBLocation.parseInput) }

        // 4. SSH address (`host:/path`, `user@host:/path`, `sftp://…`).
        //    Existence is not checked here: connecting and listing run asynchronously.
        return RemoteLocation.connectionInput(trimmed).flatMap(RemoteLocation.parseUserInput)
    }

    /// Resolves a local path that leads into a supported archive.
    ///
    /// The status bar, "Copy Current Path" and this editor show an archive location as
    /// "/Users/me/Projects/Team Offsite.zip/photos" — the archive file with the folder inside
    /// it appended. Walking up from the typed path, the first existing item must be a regular
    /// file with a supported archive extension; the remainder is the folder inside the archive.
    ///
    /// - Parameter path: An absolute path (tilde already expanded) that is not an existing directory.
    /// - Returns: The archive file's URL, with the folder inside the archive as the URL fragment
    ///   (none for the archive itself); `nil` when the path does not lead into an archive. Whether
    ///   that folder exists in the archive is checked when the archive is opened.
    static func archiveTarget(forPath path: String) -> URL? {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var inside: [String] = []
        while url.path != "/" {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue, ArchiveService.isSupported(url),
                      var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
                components.fragment = inside.isEmpty ? nil : inside.joined(separator: "/")
                return components.url
            }
            inside.insert(url.lastPathComponent, at: 0)
            url = url.deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }

    private var separator: some View {
        Image(systemName: "chevron.compact.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: Self.separatorWidth)
    }

    private func collapsedMenu(_ collapsed: [Segment]) -> some View {
        Menu {
            ForEach(collapsed) { segment in
                Button(segment.title) { onNavigate(segment.url) }
            }
        } label: {
            Text("…")
                .font(.system(size: NSFont.systemFontSize + 1, weight: .bold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Parent Folders")
    }

    // MARK: - Segment layout

    static func segments(for url: URL) -> [Segment] {
        // Archive: the crumbs of the real folder above the archive (clicking one
        // leaves the archive), then the archive file as the root crumb (→ archive
        // root), then the internal path with cumulative archive:// URLs — the
        // same order as the status-bar path "/Users/…/Team Offsite.zip/photos".
        if ArchiveLocation.isArchive(url),
           let fileURL = ArchiveLocation.fileURL(for: url),
           let rootURL = ArchiveLocation.rootURL(for: url) {
            var result = segments(for: fileURL.deletingLastPathComponent())
            result.append(Segment(title: fileURL.lastPathComponent, url: rootURL))
            var current = rootURL
            for component in ArchiveLocation.internalPath(for: url)
                .split(separator: "/", omittingEmptySubsequences: true) {
                current.appendPathComponent(String(component), isDirectory: true)
                result.append(Segment(title: String(component), url: current))
            }
            return result
        }
        // Remote: first segment = host (→ remote root), then the
        // path components with cumulative sftp URLs.
        if RemoteLocation.isRemote(url), let host = RemoteLocation.endpoint(for: url) {
            var result: [Segment] = []
            if let rootURL = RemoteLocation.url(host: host, path: "/") {
                result.append(Segment(title: host.description, url: rootURL))
            }
            var current = ""
            for component in RemoteLocation.remotePath(for: url)
                .split(separator: "/", omittingEmptySubsequences: true) {
                current += "/" + component
                if let segURL = RemoteLocation.url(host: host, path: current) {
                    result.append(Segment(title: String(component), url: segURL))
                }
            }
            return result
        }
        let components = url.standardizedFileURL.pathComponents
        var result: [Segment] = []
        var current = URL(fileURLWithPath: "/")
        for (index, component) in components.enumerated() {
            if index == 0 {
                result.append(Segment(title: "/", url: current))
            } else {
                // Every segment is a folder. Without the hint Foundation asks the
                // file system (lstat) on the main thread, where an unresponsive
                // network volume freezes the app.
                current.appendPathComponent(component, isDirectory: true)
                result.append(Segment(title: component, url: current))
            }
        }
        return result
    }

    private static func chipWidth(_ title: String) -> CGFloat {
        let width = (title as NSString).size(withAttributes: [.font: segmentFont]).width
        return ceil(width) + 10
    }

    private static func runWidth(_ run: ArraySlice<Segment>) -> CGFloat {
        guard !run.isEmpty else { return 0 }
        let chips = run.reduce(CGFloat(0)) { $0 + chipWidth($1.title) }
        return chips + separatorWidth * CGFloat(run.count - 1)
    }

    /// Decides which trailing segments fit in the fixed width; the rest collapse into the "…" menu.
    ///
    /// It computes against a constant width, so it never depends on reactive layout
    /// and causes no measurement flicker.
    private static func resolveLayout(for url: URL) -> (collapsed: [Segment], shown: [Segment]) {
        let all = segments(for: url)
        guard !all.isEmpty else { return ([], []) }
        let available = totalWidth - horizontalInset * 2 - copyButtonWidth - 6

        if runWidth(all[...]) <= available {
            return ([], all)
        }
        var shownCount = 1
        while shownCount < all.count {
            let candidate = all.suffix(shownCount + 1)
            if ellipsisWidth + separatorWidth + runWidth(candidate) > available {
                break
            }
            shownCount += 1
        }
        let shown = Array(all.suffix(shownCount))
        let collapsed = Array(all.prefix(all.count - shownCount))
        return (collapsed, shown)
    }
}

/// A single clickable path segment; the label underlines while hovered.
private struct SegmentButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: NSFont.systemFontSize, weight: .medium))
                .underline(isHovering)
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Finder integration: macOS service "Show in SudoCommander"

/// Provides the service handler that the `NSServices` declaration in Info.plist references.
///
/// The Finder writes the selected file and folder URLs to the service pasteboard;
/// the handler forwards them to the app. It is a singleton because the
/// `servicesProvider` (set in the AppDelegate) and the AppViewModel (connected via
/// `.onAppear` in the app) must find each other without a direct reference between
/// the AppKit delegate and the SwiftUI state.
final class FinderServiceProvider: NSObject {
    static let shared = FinderServiceProvider()

    /// URLs that arrived before `onShow` was wired up, e.g. when the service cold-starts the app.
    ///
    /// Setting `onShow` (in the app's `.onAppear`) replays them. A second early call
    /// replaces them.
    private var pendingURLs: [URL]?

    /// Set by the app with access to the AppViewModel; setting it replays buffered URLs.
    var onShow: (([URL]) -> Void)? {
        didSet {
            guard let onShow, let pending = pendingURLs, !pending.isEmpty else { return }
            pendingURLs = nil
            onShow(pending)
        }
    }

    /// Handles the service message `showInSudoCommander` (the `NSMessage` in Info.plist).
    ///
    /// AppKit dictates the signature for service providers (`message:userData:error:`).
    @objc func showInSudoCommander(_ pboard: NSPasteboard,
                                   userData: String?,
                                   error: AutoreleasingUnsafeMutablePointer<NSString>?) {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: opts) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let onShow = self.onShow {
                onShow(urls)
            } else {
                // App is starting cold → buffer until onShow is wired up.
                self.pendingURLs = urls
            }
        }
    }
}

/// The app delegate: sets up text editing, window tabbing and the Finder service at launch.
///
/// While the app launches, it makes every `NSTextField` use the literal field editor
/// (`installPlainFieldEditor()`) and turns macOS window tabs off. Once launched, it
/// registers the service provider: `NSUpdateDynamicServices()` makes macOS read the
/// service declaration at once, and `enableFinderServiceIfNeeded()` writes the
/// service's status entry.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.installPlainFieldEditor()
        // The panels have tabs of their own; macOS's window tabs would only add
        // "Show Tab Bar" and "Show All Tabs" to the View menu.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    /// Makes every `NSTextField` edit with the literal field editor.
    ///
    /// This covers the name and path prompts and the path editor: macOS's
    /// double-space period must not change names and paths. SwiftUI's own
    /// text fields (search, server address, inspector find) keep SwiftUI's editor.
    static func installPlainFieldEditor() {
        NSTextField.cellClass = PlainTextFieldCell.self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = FinderServiceProvider.shared
        NSUpdateDynamicServices()
        enableFinderServiceIfNeeded()
    }

    /// Untranslated title of the Finder service, the `NSMenuItem` default in Info.plist.
    ///
    /// `ServicesMenu.strings` localizes it. macOS keys the service status by this
    /// title, so both must stay identical.
    static let finderServiceTitle = "Show in SudoCommander"

    /// Returns the key of the Finder service in the `pbs` domain's `NSServicesStatus`.
    static func finderServiceStatusKey(bundleID: String) -> String {
        "\(bundleID) - \(finderServiceTitle) - showInSudoCommander"
    }

    /// Enables the Finder service "Show in SudoCommander" in the context menu.
    ///
    /// It writes the service's entry into the service status preferences (the `pbs`
    /// domain), so the user need not enable it in System Settings (Keyboard →
    /// Keyboard Shortcuts → Services). It writes only if no entry exists yet: a user
    /// who disabled the service keeps that choice. There is no official API for
    /// this; the format is stable on macOS 12–26, and the app ships outside the App
    /// Store anyway.
    private func enableFinderServiceIfNeeded() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let key = Self.finderServiceStatusKey(bundleID: bundleID)
        guard let prefs = UserDefaults(suiteName: "pbs") else { return }

        var status = prefs.dictionary(forKey: "NSServicesStatus") ?? [:]
        guard status[key] == nil else { return }   // Respect the user's decision

        status[key] = [
            "enabled_context_menu": 1,
            "enabled_services_menu": 1,
            "presentation_modes": ["ContextMenu": 1, "ServicesMenu": 1]
        ]
        prefs.set(status, forKey: "NSServicesStatus")

        // Have pbs re-read the changed status immediately (best effort;
        // non-sandboxed, therefore permitted). If that fails, the entry takes
        // effect at the latest on the next login / menu build.
        let flush = Process()
        flush.executableURL = URL(fileURLWithPath: "/System/Library/CoreServices/pbs")
        flush.arguments = ["-flush"]
        try? flush.run()
    }
}
