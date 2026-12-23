import SwiftUI

/// Elements the guided first-launch tour points to.
///
/// Views mark themselves with `.onboardingAnchor(_:)`. `ContentView` collects their frames
/// through `OnboardingAnchorKey` and passes them to the overlay.
enum OnboardingTarget: Hashable {
    case leftPanel, functionBar, fileList, tabBar, places, search, columnNavigator
}

/// Collects the bounds of all marked tour targets.
struct OnboardingAnchorKey: PreferenceKey {
    static let defaultValue: [OnboardingTarget: Anchor<CGRect>] = [:]
    static func reduce(value: inout [OnboardingTarget: Anchor<CGRect>],
                       nextValue: () -> [OnboardingTarget: Anchor<CGRect>]) {
        // On a (theoretical) key collision the newer anchor wins; otherwise a
        // stale frame could remain during a transition.
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    /// Marks the view as a tour target.
    ///
    /// `nil` sets no anchor, for views that are a target on one panel side only.
    @ViewBuilder
    func onboardingAnchor(_ target: OnboardingTarget?) -> some View {
        if let target {
            anchorPreference(key: OnboardingAnchorKey.self, value: .bounds) { [target: $0] }
        } else {
            self
        }
    }
}

/// One tour step: target (optional → centered speech bubble), title, body text.
struct OnboardingStep {
    /// Window chrome sits outside the content overlay, so these steps use a pointer.
    enum WindowTarget { case titleBar, viewAndSort, copilot }

    let target: OnboardingTarget?
    let title: String
    let body: String
    var windowTarget: WindowTarget?
    /// `true` for the context-menu step, which shows a mock-up of the right-click menu over the file list.
    ///
    /// The real NSMenu is modal and would block the tour.
    var showsContextMenuMock: Bool = false
}

/// The steps of the guided tour, in order.
enum OnboardingTour {
    // Long localized tour texts use one literal per catalog key.
    // swiftlint:disable line_length
    static let steps: [OnboardingStep] = [
        OnboardingStep(
            target: .leftPanel, title: String(localized: "Two Panels"),
            body: String(localized: "SudoCommander shows two folders side by side. One is active (slightly highlighted). Use the Tab key to switch the active panel — Copy and Move always go from the active panel into the other one.")),
        OnboardingStep(
            target: .functionBar, title: String(localized: "Function Keys"),
            body: String(localized: "This bar is your command center:\nF3 View · F4 Edit · F5 Copy · F6 Move · F7 New Folder · F8 Trash · F10 Quit.")),
        OnboardingStep(
            target: .fileList, title: String(localized: "Cursor & Selecting"),
            body: String(localized: "Use the arrow keys to move the cursor. Press Space to mark several files for a bulk action — e.g. F5 then copies the whole selection. ⌘A selects all.")),
        OnboardingStep(
            target: .fileList, title: String(localized: "Quick Selection"),
            body: String(localized: "Type the first letters of a name — the cursor jumps there (Esc resets the display). + selects by pattern such as *.pdf, − deselects, * inverts the selection of files, ⌥+ selects all files with the same extension. All of this is also in the “Selection” menu.")),
        OnboardingStep(
            target: .fileList, title: String(localized: "Drag & Drop"),
            body: String(localized: "Drag files to the other panel or onto a folder row to copy them there — several at once, from Finder too. Hold ⌘ while dragging to move instead: the folder is outlined in orange and the icons show a red “−”.")),
        OnboardingStep(
            target: .fileList, title: String(localized: "Context Menu"),
            body: String(localized: "Right-clicking a file or folder opens the context menu (see example): “Open With …”, Copy/Paste, Rename, Compress, Reveal in Finder, Get Info, and more."),
            showsContextMenuMock: true),
        OnboardingStep(
            target: nil, title: String(localized: "Create New"),
            body: String(localized: "F7 creates a new folder. Right-click ▸ “New” creates ready-made files: text file (.txt), Word document (.docx), Google document (.gdoc), or a web link (.webloc) to an address.")),
        OnboardingStep(
            target: nil, title: String(localized: "View, Edit & Open"),
            body: String(localized: "F3 opens the built-in viewer or Quick Look. ⇧F3 opens the hex/text view. Use ⌘F to find text or bytes. In hex mode, “Edit” overwrites bytes. F4 edits text or opens the default app. ⌘I reveals the file in Finder. From a content search, F3 and F4 highlight the match in supported files.")),
        OnboardingStep(
            target: nil, title: String(localized: "Compress & Extract"),
            body: String(localized: "Select items and choose right-click ▸ Compress (ZIP) — SudoCommander creates a ZIP in the opposite panel. Conversely, press Enter to step into an archive and copy files out with F5.")),
        OnboardingStep(
            target: nil, title: String(localized: "Checksum & Links"),
            body: String(localized: "“File” menu → “SHA-256 Checksum …” computes the checksums of the selected files, copies them, and verifies a download against the expected value — a checksum on the clipboard is compared automatically. “Create Symbolic Link / Alias in Other Panel” puts a link to the selection into the opposite folder.")),
        OnboardingStep(
            target: nil, title: String(localized: "Compare & Synchronize Directories"),
            body: String(localized: "From the “Commands” menu → “Compare Directories”, colored dots mark “only left”, “only right”, and “different”; the “(verify content)” variant also compares by checksum. “Synchronize Directories” (same menu) aligns both sides — left→right, right→left, or both ways, with conflict resolution.")),
        OnboardingStep(
            target: .search, title: String(localized: "Search"),
            body: String(localized: "Type a file name in the search field — the list filters instantly. Power syntax works too: *.pdf, ext:pdf,docx, >5MB (binary units, 1 MB = 1024 KB), >2025-01-01, kind:folder. Two buttons next to the field: “Aa” / document with magnifier switches between names and file contents (also ⌥F7; any encoding, Office and PDF); folder / indented list switches between this folder and all subfolders.")),
        OnboardingStep(
            target: .tabBar, title: String(localized: "Tabs"),
            body: String(localized: "Each panel has its own tabs — just like in a browser. New tab with ⌘T, close with ⌘W. This lets you keep several locations open at once. If not all tabs fit, ⌄ at the end of the bar lists them all.")),
        OnboardingStep(
            target: nil, title: String(localized: "Path Bar"),
            body: String(localized: "At the very top in the title bar (see arrow) you can click the path and type. The Tab key completes folder names (gray suggestion) — Enter switches there."),
            windowTarget: .titleBar),
        OnboardingStep(
            target: .columnNavigator, title: String(localized: "Column Navigator"),
            body: String(localized: "This button (highlighted) opens a Finder-style column browser — every panel has one, right next to its back/forward arrows. Use it to click through deep folder trees in a flash; folders drill in, files show you you're in the right place. It's pure navigation: “Go here” commits the folder into the panel — then you work as usual with F5/F6 and the rest.")),
        OnboardingStep(
            target: nil, title: String(localized: "View & Sorting"),
            body: String(localized: "In the top right (see arrow) you choose the view: standard table, larger list, or tiles. Right next to it you sort via the ↑↓ menu by Name, Date Modified, Kind, or Size — choosing the same entry again (or clicking the column header) reverses the order. There you can also reset the column widths back to default."),
            windowTarget: .viewAndSort),
        OnboardingStep(
            target: nil, title: String(localized: "Copilot"),
            body: String(localized: "After the tour, open Copilot with ⌃⇧P or the sparkles button at the top right.\n\nIn a local folder, type “Select all PDF files” and press ⌘↩. This command runs on your Mac without an account.\n\nWhen you send a question to an AI model, the selected provider receives your text."),
            windowTarget: .copilot),
        OnboardingStep(
            target: .places, title: String(localized: "Places, Servers & Eject"),
            body: String(localized: "“Places ▾” jumps to favorites, drives, and network shares. ⌘K connects to SMB/SFTP servers. Eject attached USB/SSD drives safely right from the Places menu.")),
        OnboardingStep(
            target: nil, title: String(localized: "Language, Hidden Files & Help"),
            body: String(localized: "The “Language/Sprache” menu switches between English and German (restart). “View” menu → “Appearance” chooses light, dark, or the system setting. ⌘⇧. toggles hidden files. ⌘⇧T opens a Terminal in the current folder. See the full keyboard reference anytime with F1 or under Help → SudoCommander Help."))
    ]
    // swiftlint:enable line_length

    static func highlightsCopilot(at index: Int?) -> Bool {
        guard let index, steps.indices.contains(index) else { return false }
        return steps[index].windowTarget == .copilot
    }
}

/// Spotlight overlay of the guided tour.
///
/// It dims the window, cuts a hole around the target element and shows a speech bubble
/// in the opposite window half, so the target stays visible.
/// It is operated by mouse or keyboard (Return = next, Backspace = back, Esc = skip).
struct OnboardingOverlay: View {
    let stepIndex: Int
    let rects: [OnboardingTarget: CGRect]
    let onNext: () -> Void
    let onBack: () -> Void
    let onSkip: () -> Void

    private var step: OnboardingStep { OnboardingTour.steps[stepIndex] }
    private var isLast: Bool { stepIndex == OnboardingTour.steps.count - 1 }
    private var targetRect: CGRect? { step.target.flatMap { rects[$0] } }

    var body: some View {
        GeometryReader { geo in
            // Defensive: render only for a valid index. `step` subscripts the
            // steps array and would crash if `stepIndex` were out of range
            // (e.g. in a race with a re-render).
            if OnboardingTour.steps.indices.contains(stepIndex) {
                ZStack {
                    // Dimming with a cut-out hole (even-odd) around the target.
                    Canvas { ctx, size in
                        var path = Path(CGRect(origin: .zero, size: size))
                        if let r = targetRect {
                            path.addRoundedRect(in: r.insetBy(dx: -6, dy: -6),
                                                cornerSize: CGSize(width: 10, height: 10))
                        }
                        ctx.fill(path, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                    }

                    // Highlight ring around the target.
                    if let r = targetRect {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.accentColor, lineWidth: 2.5)
                            .frame(width: r.width + 12, height: r.height + 12)
                            .position(x: r.midX, y: r.midY)
                    }

                    // Illustrative context-menu mockup over the file list.
                    if step.showsContextMenuMock, let r = targetRect {
                        contextMenuMock
                            .position(x: r.minX + 150, y: r.minY + 175)
                    }

                    switch step.windowTarget {
                    case .titleBar:
                        titleBarPointer
                    case .viewAndSort, .copilot:
                        toolbarControlsPointer
                    case nil:
                        // Wait for the anchor before placing the bubble so it doesn't jump.
                        if step.target == nil || targetRect != nil {
                            bubbleCard
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: bubbleAlignment(in: geo.size))
                                .padding(36)
                        }
                    }
                }
                .contentShape(Rectangle())   // catches all clicks (modal-like)
            }
        }
        // Esc skips the tour through the KeyEventCatcher (see `bubbleCard`).
        // No `.onExitCommand` here: two Esc handlers cancel each other out.
    }

    /// Places the speech bubble in the half opposite the target, centered when there is no target.
    private func bubbleAlignment(in size: CGSize) -> Alignment {
        guard let r = targetRect else { return .center }
        return r.midY < size.height / 2 ? .bottom : .top
    }

    /// Non-interactive mock-up of the right-click context menu for the tour; the real NSMenu is modal.
    private var contextMenuMock: some View {
        VStack(alignment: .leading, spacing: 0) {
            contextMenuRow(String(localized: "Open"), "arrow.up.forward.app")
            contextMenuRow(String(localized: "Open With …"), "app.dashed", submenu: true)
            Divider().padding(.vertical, 4)
            contextMenuRow(String(localized: "Copy"), "doc.on.doc")
            contextMenuRow(String(localized: "Paste"), "doc.on.clipboard")
            contextMenuRow(String(localized: "Rename"), "pencil")
            Divider().padding(.vertical, 4)
            contextMenuRow(String(localized: "Compress"), "archivebox")
            contextMenuRow(String(localized: "Reveal in Finder"), "folder")
            contextMenuRow(String(localized: "Get Info"), "info.circle")
            Divider().padding(.vertical, 4)
            contextMenuRow(String(localized: "Move to Trash"), "trash")
        }
        .padding(.vertical, 5)
        .frame(width: 232)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(radius: 18, y: 7)
    }

    private func contextMenuRow(_ title: String, _ icon: String, submenu: Bool = false) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 17, alignment: .center)
            Text(title).font(.callout)
            Spacer(minLength: 8)
            if submenu {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 3)
    }

    /// Pointer at the window title bar: an accent underline right below it, an upward arrow and the speech bubble.
    ///
    /// The stack is aligned at the top of the content area, because the title bar itself is
    /// window chrome and cannot be framed.
    private var titleBarPointer: some View {
        VStack(spacing: 10) {
            // "Underlines" the title bar from below (sits directly beneath it).
            RoundedRectangle(cornerRadius: 2.5)
                .fill(Color.accentColor)
                .frame(width: 480, height: 4)
                .shadow(color: .accentColor.opacity(0.6), radius: 5)
            Image(systemName: "arrow.up")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .shadow(color: .accentColor.opacity(0.5), radius: 4)
            bubbleCard
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 6)
    }

    /// Point to the rightmost Copilot button or the wider view and sort group.
    private var toolbarControlsPointer: some View {
        let copilot = step.windowTarget == .copilot
        return VStack(alignment: .trailing, spacing: 10) {
            RoundedRectangle(cornerRadius: 2.5)
                .fill(Color.accentColor)
                .frame(width: copilot ? 32 : 230, height: 4)
                .shadow(color: .accentColor.opacity(0.6), radius: 5)
            Image(systemName: "arrow.up")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .shadow(color: .accentColor.opacity(0.5), radius: 4)
            bubbleCard
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, 6)
        .padding(.trailing, copilot ? 14 : 40)
    }

    private var bubbleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Step \(stepIndex + 1) of \(OnboardingTour.steps.count)")
                .font(.caption).foregroundStyle(.secondary)
            Text(step.title).font(.title3.bold())
            Text(step.body)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            // The keyboard (Return = next, Backspace = back, Esc = skip) works
            // through the KeyEventCatcher → AppViewModel.handleKey. The buttons
            // deliberately have no keyboard shortcuts: Return would also fire the
            // default button (a double step), and macOS delivers Esc as
            // `cancelOperation:`, which the catcher intercepts, not as a key equivalent.
            HStack(spacing: 10) {
                Button("Skip", action: onSkip)
                Spacer()
                if stepIndex > 0 {
                    Button("Back", action: onBack)
                }
                Button(isLast ? "Done" : "Next", action: onNext)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .padding(18)
        // Fixed width, not maxWidth: otherwise SwiftUI computes the ideal text
        // height for a different width than it renders, and the body text is
        // cut off mid-word. With a fixed width the line breaks are
        // deterministic, and `.fixedSize` yields the correct height.
        .frame(width: 360, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(radius: 22, y: 8)
    }
}
