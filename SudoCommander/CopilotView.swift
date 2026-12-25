import AppKit
import SwiftUI

/// The sidebar and the two file panels share the window's width. Reserve
/// space for the native divider as well as the Copilot resize handle.
struct CopilotLayout {
    static let grip: CGFloat = 8
    static let minimumPanelWidth: CGFloat = 440
    static let minimumWidth: CGFloat = 350

    let range: ClosedRange<CGFloat>

    init(size: CGSize) {
        let available = size.width - 2 * Self.minimumPanelWidth - 10 - Self.grip
        range = Self.minimumWidth...max(Self.minimumWidth, min(600, available))
    }

    func clamp(_ value: CGFloat) -> CGFloat {
        min(max(range.lowerBound, value), range.upperBound)
    }
}

/// Keep both panel views and the draft alive when the window changes size.
struct CopilotWorkspace<Panels: View>: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var copilot: CopilotSession
    @State private var width = CopilotLayout.minimumWidth
    @GestureState private var translation: CGFloat = 0
    @ViewBuilder let panels: () -> Panels

    var body: some View {
        GeometryReader { proxy in
            let layout = CopilotLayout(size: proxy.size)
            HStack(spacing: 0) {
                panels().frame(maxWidth: .infinity, maxHeight: .infinity)
                if copilot.isOpen {
                    splitter(layout)
                    CopilotView(left: app.left, right: app.right)
                        .frame(width: layout.clamp(layout.clamp(width) - translation))
                }
            }
        }
    }

    private func splitter(_ layout: CopilotLayout) -> some View {
        func resize(by delta: CGFloat) {
            width = layout.clamp(layout.clamp(width) + delta)
        }
        return ZStack {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
            Capsule().fill(.secondary).frame(width: 3, height: 32)
        }
        .frame(width: CopilotLayout.grip)
        .contentShape(Rectangle())
        .background(CopilotResizeCursor())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($translation) { drag, value, _ in value = drag.translation.width }
                .onEnded { drag in resize(by: -drag.translation.width) }
        )
        .accessibilityElement()
        .accessibilityLabel("Resize Copilot")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: resize(by: 24)
            case .decrement: resize(by: -24)
            @unknown default: break
            }
        }
    }
}

private struct CopilotResizeCursor: NSViewRepresentable {
    final class CursorView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}
}

/// The complete local command menu, grouped independently of parser order.
enum CopilotMenuGroup: CaseIterable {
    case files, panels, selection, visibility, sorting, navigation

    var title: String {
        switch self {
        case .files: return String(localized: "Files and Folders")
        case .panels: return String(localized: "Both Panels")
        case .selection: return String(localized: "Selection")
        case .visibility: return String(localized: "Search and View")
        case .sorting: return String(localized: "Sort By")
        case .navigation: return String(localized: "Navigation")
        }
    }

    var actions: [CopilotAction] {
        switch self {
        case .files: return [.viewFile, .editFile, .renameFile, .copy, .move, .newFolder, .multiRename, .packZip]
        case .panels: return [.switchPanel, .showFolderRight, .showFolderLeft, .compare, .sync, .swapTabs]
        case .selection: return [.markMask, .selectAll, .unmark, .invert]
        case .visibility: return [.search, .quickFilter, .showHidden, .hideHidden]
        case .sorting: return [.sortName, .sortExtension, .sortSize, .sortDate]
        case .navigation: return [.openFolder, .up, .back, .forward, .newTab, .refresh]
        }
    }
}

/// An open menu may outlive the direction it displayed. A changed panel or
/// direct-mode setting must never turn an earlier click into a direct copy.
struct CopilotCopyButton: Equatable {
    let direct: Bool
    let source: PanelSide
    let context: CopilotContext?

    var enabled: Bool { context?.canQuickCopy == true }

    func matches(_ current: Self, for action: CopilotAction) -> Bool {
        guard action.isSelectionOnly, let context, let updated = current.context else { return self == current }
        return direct == current.direct && source == current.source && context.sameActivePanel(as: updated)
    }

    var title: String {
        guard direct else { return String(localized: "Copy") }
        return source == .left ? String(localized: "Copy Now →") : String(localized: "← Copy Now")
    }

    var help: String {
        if let failure = context?.quickCopyFailure { return failure.localizedDescription }
        if let file = context?.cursorFileForCopy {
            return direct ? String(localized: "Copy “\(file.name)” to the other panel now")
                : String(localized: "Preview copying “\(file.name)” to the other panel")
        }
        guard direct else { return String(localized: "Preview copying the marked items") }
        return source == .left
            ? String(localized: "Copy the marked items from left to right now")
            : String(localized: "Copy the marked items from right to left now")
    }
}

private struct CopilotFilenamePreview: View {
    let offer: CopilotFilename.Offer

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let output = offer.name.previous {
                Text(verbatim: output.fromLeft ? String(localized: "Left") : String(localized: "Right"))
                    .font(.caption).foregroundStyle(Color.themeInfoText)
            }
            Text(verbatim: offer.name.source.name)
            Text(verbatim: "→ " + offer.name.target).fontWeight(.semibold)
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }
}

private struct CopilotView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var copilot: CopilotSession
    @State private var settings = false
    @State private var focusToken = UUID()
    @State private var awaitingAnalysisDismissal = false
    @ObservedObject var left: PanelViewModel
    @ObservedObject var right: PanelViewModel

    var body: some View {
        let displayed = copyButton
        let copyEnabled = displayed.enabled && copilot.draft.isEmpty
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 10) {
                VStack(spacing: 9) {
                    if copilot.provider != .offline && !copilot.canLoadForAdvice && !(copilot.accountPending && copilot.readyToAsk) {
                        CopilotModelChoice(openSettings: openSettings)
                            .disabled(copilot.editingAction != nil)
                    }
                    CopilotFolders(left: left, right: right, active: app.activeSide,
                                   preview: copilot.preview, direct: displayed.direct && copyEnabled)
                    actions(displayed, copyEnabled: copyEnabled)
                }
                Divider()
                transcript
                composer
            }
            .padding(10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .disabled(app.hasActiveModal || app.onboardingStepIndex != nil)
        .onChange(of: copilot.editingAction) { _, action in
            if action != nil { focusToken = UUID() }
        }
        .onChange(of: app.copilotAnalysis?.id) { _, current in
            if current != nil { awaitingAnalysisDismissal = true } else { restoreAnalysisFocus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            restoreAnalysisFocus()
            copilot.resumeDraftAfterSheet()
        }
        .onChange(of: app.hasActiveModal) { _, open in if !open { copilot.resumeDraftAfterSheet() } }
        .sheet(isPresented: $settings, onDismiss: resume) {
            CopilotViewSettings()
                .environmentObject(copilot)
        }
        .sheet(isPresented: Binding(
            get: { copilot.showWelcome && !settings },
            set: { if !$0 && !settings { copilot.dismissWelcome() } }
        )) {
            CopilotWelcome()
                .environmentObject(copilot)
        }
    }

    private func openSettings() {
        app.panelCommand {
            copilot.cancel()
            settings = true
        }
    }

    private func resume() {
        copilot.resumeDraft()
        focusToken = UUID()
    }

    // The request can clear before AppKit releases the sheet. Wait for both
    // events to restore typing without taking focus from a different dialog.
    private func restoreAnalysisFocus() {
        guard awaitingAnalysisDismissal, app.copilotAnalysis == nil, !app.commandsBlockedBySheet else { return }
        awaitingAnalysisDismissal = false
        guard copilot.isOpen, !settings, !copilot.showWelcome, app.onboardingStepIndex == nil else { return }
        focusToken = UUID()
    }

    private var header: some View {
        HStack(spacing: 6) {
            Label("Copilot", systemImage: "sparkles")
                .labelStyle(.titleAndIcon)
                .font(.headline)
                .foregroundStyle(Color.themeAccentText)
            Picker("Provider", selection: $copilot.provider) {
                ForEach(CopilotProvider.allCases, id: \.self) { provider in
                    Text(verbatim: provider.title).tag(provider)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .disabled(copilot.busy || copilot.editingAction != nil)
            Spacer(minLength: 0)
            if copilot.directMode {
                Label("Direct", systemImage: "bolt.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.themeWarningText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.13), in: Capsule())
                    .fixedSize()
                    .help("Direct mode is on")
            }
            Button(action: openSettings) { Label("Copilot Settings", systemImage: "gearshape") }
                .help("Copilot Settings")
                .disabled(copilot.editingAction != nil)
            Button { app.panelCommand { copilot.toggle(app) } } label: {
                Label("Close Copilot", systemImage: "xmark")
            }
            .help("Close Copilot")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 37)
        .background(Color.accentColor.opacity(0.06))
    }

    private var copyButton: CopilotCopyButton {
        if let preview = copilot.preview, preview.action == .copy || preview.action == .move {
            return CopilotCopyButton(direct: copilot.directMode, source: preview.fromLeft ? .left : .right, context: nil)
        }
        let ready = canChoose && copilot.draft.isEmpty
        return CopilotCopyButton(direct: copilot.directMode, source: app.activeSide, context: ready ? CopilotActions.context(app) : nil)
    }

    private var canChoose: Bool {
        copilot.isOpen && !copilot.busy && !copilot.fromModel && copilot.preview == nil
            && copilot.fileChoices.isEmpty && copilot.editingAction == nil && !app.isFileOperationActive && !app.isDeepCompareActive
            && !settings && !copilot.showWelcome && app.onboardingStepIndex == nil
    }

    private func actions(_ displayed: CopilotCopyButton, copyEnabled: Bool) -> some View {
        let copyHelp = copilot.draft.isEmpty ? displayed.help : (copilot.transferHint ?? displayed.help)
        return HStack(spacing: 4) {
            Button { choose(.copy, displayed: displayed) } label: {
                if displayed.direct {
                    Text(verbatim: displayed.title)
                } else {
                    Label(displayed.title, systemImage: "doc.on.doc")
                }
            }
            .help(copyHelp)
            .accessibilityLabel(Text(verbatim: copyHelp))
            .controlSize(.small)
            .disabled(!copyEnabled)
            Button { choose(.move, displayed: displayed) } label: { Label("Move", systemImage: "arrow.right.square") }
                .controlSize(.small)
                .disabled(copilot.transferHint != nil)
                .help(copilot.transferHint ?? String(localized: "Move"))
            Spacer(minLength: 0)
            Button { analyze(documents: false) } label: {
                Label("Analyze Folder…", systemImage: "list.bullet.rectangle")
                    .labelStyle(.iconOnly)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help("Analyze Folder…")
            Button { analyze(documents: true) } label: {
                Label("Analyze Documents…", systemImage: "doc.text.magnifyingglass")
                    .labelStyle(.iconOnly)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help("Analyze Documents…")
            Menu {
                ForEach(CopilotMenuGroup.allCases, id: \.self) { group in
                    Menu(group.title) {
                        ForEach(group.actions, id: \.self) { action in
                            Button(menuTitle(action, displayed: displayed)) {
                                choose(action, displayed: displayed)
                            }
                            .disabled(!copilot.draft.isEmpty || (action == .copy && !copyEnabled)
                                      || (action == .move && !copilot.canMoveSelectionOrCursor))
                        }
                    }
                }
                Divider()
                Button("Analyze Folder…") { analyze(documents: false) }
                Button("Analyze Documents…") { analyze(documents: true) }
            } label: { Label("More Actions", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .labelStyle(.iconOnly)
                .help("More Actions")
                .fixedSize()
        }
        .disabled(!canChoose)
    }

    private func analyze(documents: Bool) {
        app.panelCommand {
            guard canChoose else { return }
            if let editor = NSApp.keyWindow?.firstResponder as? CopilotTextView, editor.hasMarkedText() { return }
            if documents { copilot.openDocuments() } else { copilot.openAnalysis() }
        }
    }

    private func menuTitle(_ action: CopilotAction, displayed: CopilotCopyButton) -> String {
        switch action {
        case .copy: return displayed.title
        case .move: return String(localized: "Move")
        default: return action.title
        }
    }

    private func choose(_ action: CopilotAction, displayed: CopilotCopyButton) {
        app.panelCommand {
            guard canChoose, currentInput, copilot.draft.isEmpty, displayed.matches(copyButton, for: action),
                  action != .copy || displayed.enabled else { return }
            copilot.choose(action)
            focusToken = UUID()
        }
    }

    private var transcript: some View {
        VStack(spacing: 5) {
            if copilot.analysis.skipReview {
                CopilotReviewWarning(analysis: copilot.analysis)
            }
            HStack {
                Text("Conversation").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Clear") { copilot.clear() }
                    .buttonStyle(.link)
                    .disabled(copilot.busy || copilot.editingAction != nil || (copilot.messages.isEmpty && copilot.notice.isEmpty))
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if copilot.messages.isEmpty && copilot.notice.isEmpty && copilot.draft.isEmpty && canChoose {
                            example
                        }
                        ForEach(copilot.messages) { message in
                            bubble(message)
                        }
                        if !copilot.notice.isEmpty {
                            Text(verbatim: copilot.notice)
                                .foregroundStyle(Color.themeInfoText)
                                .textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.vertical, 2)
                }
                .onChange(of: copilot.messages.last?.id, initial: true) { reader.scrollTo("end", anchor: .bottom) }
                .onChange(of: copilot.renameOffer?.id) { reader.scrollTo("end", anchor: .bottom) }
                .onChange(of: copilot.lastSearch?.proposedTarget) {
                    if copilot.lastSearch?.messageID == copilot.messages.last?.id { reader.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: copilot.busy) {
                    if !copilot.busy && copilot.messages.last?.suggestions.isEmpty == false { reader.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: copilot.notice) { reader.scrollTo("end", anchor: .bottom) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var example: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Try a command without an account")
                .foregroundStyle(Color.themeInfoText)
            Button("Copy all PNG files") {
                copilot.draft = String(localized: "Copy all PNG files")
                focusToken = UUID()
            }
            .buttonStyle(.link)
            .disabled(copilot.busy)
        }
    }

    private func bubble(_ message: CopilotMessage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(message.isUser ? String(localized: "You") : String(localized: "Copilot"))
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.themeAccentText)
            if let search = copilot.lastSearch, search.messageID == message.id, let matches = search.matches {
                CopilotSearchResponse(search: search, matches: matches, summary: search.summary ?? message.text,
                                      canArchive: copilot.canArchiveSearch(message.id)) { target in
                    app.panelCommand {
                        guard !settings, currentInput else { return }
                        copilot.archiveSearch(message.id, target: target)
                    }
                }
            } else {
                let filename = message.id == copilot.messages.last?.id ? copilot.renameOffer?.name : nil
                Text(verbatim: filename?.displayAnswer(message.text) ?? message.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let offer = copilot.renameOffer, copilot.draft.isEmpty, message.id == copilot.messages.last?.id {
                CopilotFilenamePreview(offer: offer)
                Button {
                    guard !settings, currentInput else { return }
                    copilot.renameFile(offer.id)
                    focusToken = UUID()
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .disabled(!copilot.acceptsInput || !offer.isCurrent(in: app))
                .buttonStyle(.borderedProminent)
                .accessibilityValue(Text(verbatim: offer.name.detail))
            }
            ForEach(message.suggestions.indices, id: \.self) { index in
                let offer = message.suggestions[index]
                if message.suggestions.count > 1 || !message.text.contains(offer.label) {
                    Text(verbatim: offer.label).fontWeight(.medium)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled).padding(.top, 3)
                }
                if copilot.canAdopt(message, at: index) {
                    suggestionButtons(offer, message: message, index: index)
                }
            }
        }
        .padding(9)
        .background(message.isUser ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 9))
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }

    @ViewBuilder private func suggestionButtons(_ offer: CopilotSuggestion, message: CopilotMessage, index: Int) -> some View {
        let plan = offer.requiresPanels ? copilot.suggestedPreview : nil
        if let plan {
            previewDetail(plan)
            if plan.action == .packZip { CopilotMatchesButton(items: plan.archiveItems, root: plan.archiveRoot) }
        }
        let title = offer.requiresPanels ? plan?.title : String(localized: "Start Search")
        if let title, copilot.canRunSuggestion(message, at: index) {
            Button {
                app.panelCommand {
                    guard !settings, currentInput, copilot.canRunSuggestion(message, at: index) else { return }
                    copilot.adopt(message.id, at: index)
                    focusToken = UUID()
                }
            } label: {
                Label(title, systemImage: offer.requiresPanels ? "play.fill" : "magnifyingglass")
            }
            .buttonStyle(.borderedProminent)
            .accessibilityValue(Text(verbatim: offer.label))
        }
        Button("Review Suggestion") {
            app.panelCommand {
                guard !settings, currentInput, copilot.canAdopt(message, at: index) else { return }
                copilot.editSuggestion(message.id, at: index)
                focusToken = UUID()
            }
        }
        .buttonStyle(.link)
        .help("Review this suggestion without running it.")
    }

    private var composer: some View {
        let submission = copilot.primarySubmission
        return VStack(alignment: .leading, spacing: 6) {
            if let action = copilot.editingAction {
                argumentHeading(action)
            } else if let offer = copilot.renameOffer, !copilot.draft.isEmpty {
                ViewThatFits(in: .vertical) {
                    CopilotFilenamePreview(offer: offer)
                    ScrollView { CopilotFilenamePreview(offer: offer) }
                }
                .frame(maxHeight: 100).fixedSize(horizontal: false, vertical: true)
                .help(offer.name.detail)
            } else if let preview = copilot.preview {
                let summary = VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: copilot.hint).fontWeight(.semibold)
                    previewDetail(preview)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 5) {
                    if let mode = preview.searchMode {
                        summary.lineLimit(3).truncationMode(.middle)
                        searchPicker(preview, mode: mode)
                    } else {
                        ViewThatFits(in: .vertical) {
                            summary
                            ScrollView { summary }
                        }
                        .frame(maxHeight: 86).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(6)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .help(preview.detail)
            } else if !copilot.composerHint.isEmpty {
                Text(verbatim: copilot.composerHint)
                    .font(.callout)
                    .foregroundStyle(Color.themeInfoText)
                    .lineLimit(copilot.sendsDraftOnly || copilot.questionState == .switchingToAdvice ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(copilot.composerHint)
            }
            input(copilot.editingAction, submission: submission)
            HStack {
                if copilot.busy { ProgressView().controlSize(.small) }
                if copilot.busy || copilot.fromModel || copilot.preview != nil
                    || copilot.editingAction != nil || !copilot.fileChoices.isEmpty {
                    Button("Cancel") { cancel() }
                }
                Spacer(minLength: 0)
                if let preview = copilot.preview, preview.action == .packZip {
                    CopilotMatchesButton(items: preview.archiveItems, root: preview.archiveRoot)
                        .id(preview.id)
                }
                if !copilot.fileChoices.isEmpty {
                    Menu("Select File…") {
                        ForEach(copilot.fileChoices) { choice in
                            Button {
                                app.panelCommand {
                                    guard !settings, currentInput else { return }
                                    copilot.selectFile(choice)
                                }
                            } label: {
                                Text(verbatim: choice.name)
                            }
                        }
                    }
                    .fixedSize()
                } else if copilot.canLoadForAdvice {
                    Button("Load ChatGPT Account") {
                        app.panelCommand {
                            guard !settings, currentInput, copilot.canLoadForAdvice else { return }
                            copilot.loadChatGPTAccount()
                        }
                    }
                } else if copilot.canRepeatQuestion {
                    Button("Retry Question") {
                        app.panelCommand {
                            guard !settings, currentInput else { return }
                            copilot.repeatQuestion()
                        }
                    }
                } else if !copilot.busy {
                    Button {
                        submit(submission)
                    } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: copilot.primaryTitle)
                            if copilot.preview?.action != .packZip {
                                Text(verbatim: copilot.editingAction == nil ? "⌘↩" : "↩").font(.caption)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(submission == nil)
                }
            }
            if let advice = copilot.copyAdviceSubmission {
                HStack(spacing: 8) {
                    Button(copilot.sendTitle) { submit(advice) }.buttonStyle(.link)
                    Text("Only your text will be sent.")
                        .font(.caption).foregroundStyle(Color.themeInfoText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if copilot.canLoadForAdvice {
                Text("Load the account to ask for a suggestion. Your text stays here until you send it.")
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if copilot.offersDocuments {
                Label("Review files and excerpts locally before sharing anything.", systemImage: "doc.text.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if copilot.offersAnalysis {
                CopilotAnalysisDisclosure(analysis: copilot.analysis)
            } else if copilot.canRepeatQuestion || (copilot.readyToAsk && copilot.canAsk) {
                Label("Sends your question, up to 3 recent exchanges, active side, mark count and actions. Clear resets the chat.",
                      systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .popover(item: $copilot.folderPicker) { offer in
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose one folder to review. Your marks will stay as they are.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(offer.folders) { folder in
                            Button { reviewCopy(offer, folder: folder) } label: {
                                Label { Text(verbatim: folder.name) } icon: { Image(systemName: "folder") }
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.link)
                        }
                    }
                }.frame(maxHeight: 230)
            }
            .padding(12)
            .frame(width: 310)
        }
    }

    private func reviewCopy(_ offer: CopilotDialogue.MissingMark, folder: FileItem) {
        app.panelCommand {
            guard !settings, currentInput else { return }
            copilot.reviewCopy(offer, folder: folder)
        }
    }

    private func searchPicker(_ preview: CopilotPreview, mode: CopilotSearchMode) -> some View {
        Picker("Search for", selection: Binding(get: { mode }, set: { choice in
            app.panelCommand {
                guard !settings, currentInput else { return }
                copilot.selectSearchMode(choice, for: preview)
            }
        })) {
            Text("Part of name").tag(CopilotSearchMode.partialName)
            Text("File contents").tag(CopilotSearchMode.content)
            Text("Exact name").tag(CopilotSearchMode.exactName)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
    }

    /// Keep the last components of both paths visible in the narrow sidebar.
    /// The complete text stays available for selection and in the tooltip.
    @ViewBuilder private func previewDetail(_ preview: CopilotPreview) -> some View {
        let rows = preview.detail.components(separatedBy: "\n")
        if rows.count > 1 {
            ForEach(rows.indices, id: \.self) { index in
                Text(verbatim: rows[index])
                    .font(index == 0 ? .callout : .caption)
                    .lineLimit(index == 0 && preview.action == .packZip ? 2 : 1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        } else {
            Text(verbatim: preview.detail).textSelection(.enabled)
        }
    }

    private func argumentHeading(_ action: CopilotAction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: CopilotInput.prompt(for: action)).fontWeight(.semibold)
                Spacer(minLength: 4)
                if copilot.fromModel {
                    Label("Model suggestion", systemImage: "sparkles")
                        .foregroundStyle(Color.themeAccentText)
                        .font(.caption)
                }
            }
            if let preview = copilot.preview {
                Text(verbatim: preview.detail)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .font(.callout)
                    .foregroundStyle(Color.themeInfoText)
                    .help(preview.detail)
            } else if !copilot.hint.isEmpty {
                Text(verbatim: copilot.hint)
                    .lineLimit(4)
                    .font(.callout)
                    .foregroundStyle(Color.themeInfoText)
                    .help(copilot.hint)
            }
        }
    }

    private func input(_ action: CopilotAction?, submission: CopilotSubmission?) -> some View {
        let binding = Binding(
            get: { action == nil ? copilot.draft : copilot.argument },
            set: { value in
                guard copilot.editingAction == action else { return }
                if action == nil { copilot.draft = value } else { copilot.argument = value }
            }
        )
        return CopilotInput(text: binding, focusToken: focusToken, busy: copilot.busy, argumentAction: action,
                            submit: { submit(submission) }, leave: { if action == nil { app.focusCommander() } else { cancel() } },
                            switchPanel: switchPanel)
            .frame(height: action == nil ? 84 : 36)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor.opacity(0.55), lineWidth: 1))
            .overlay(alignment: .topLeading) {
                if binding.wrappedValue.isEmpty {
                    Text(verbatim: CopilotInput.prompt(for: action))
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
    }

    private func cancel() {
        app.panelCommand {
            copilot.cancelFromInput()
            focusToken = UUID()
        }
    }

    private func switchPanel() {
        app.panelCommand {
            guard app.onboardingStepIndex == nil, !settings, !copilot.showWelcome, copilot.isOpen else { return }
            if app.handleKey(.tab) { app.focusCommander() }
        }
    }

    private var currentInput: Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? CopilotTextView else { return true }
        let expected = copilot.editingAction == nil ? copilot.draft : copilot.argument
        return !editor.hasMarkedText() && editor.argumentAction == copilot.editingAction
            && editor.string.utf8.elementsEqual(expected.utf8)
    }

    private func submit(_ submission: CopilotSubmission?) {
        app.panelCommand {
            guard app.onboardingStepIndex == nil, !settings, !copilot.showWelcome,
                  copilot.isOpen, !copilot.busy, currentInput else { return }
            copilot.submit(submission)
        }
    }
}

/// Use the proposed direction even if the destination currently has focus.
struct CopilotFolders: View {
    @ObservedObject var left: PanelViewModel
    @ObservedObject var right: PanelViewModel
    let active: PanelSide
    let preview: CopilotPreview?
    let direct: Bool

    static func arrow(for action: CopilotAction?, fromLeft: Bool) -> String? {
        switch action {
        case .copy, .move: return fromLeft ? "arrow.right" : "arrow.left"
        case .compare, .sync, .swapTabs: return "arrow.left.arrow.right"
        case .showFolderLeft: return "arrow.left"
        case .showFolderRight: return "arrow.right"
        default: return nil
        }
    }

    var body: some View {
        let arrow = Self.arrow(for: preview?.action ?? (direct ? .copy : nil), fromLeft: preview?.fromLeft ?? (active == .left))
        HStack(spacing: 6) {
            folder(.left, url: left.currentURL)
            if let arrow {
                Image(systemName: arrow)
                    .foregroundStyle(Color.themeAccentText)
                    .accessibilityHidden(true)
            }
            folder(.right, url: right.currentURL)
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func folder(_ side: PanelSide, url: URL) -> some View {
        let name = url.lastPathComponent
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: heading(for: side))
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
            HStack(spacing: 4) {
                Image(systemName: "folder").foregroundStyle(Color.themeAccentText)
                    .accessibilityHidden(true)
                Text(verbatim: name.isEmpty ? "/" : name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.isFileURL ? url.path : name)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(for side: PanelSide) -> String {
        if (direct && preview == nil) || preview?.action == .copy || preview?.action == .move {
            let fromLeft = preview?.fromLeft ?? (active == .left)
            if side == .left {
                return fromLeft ? String(localized: "Source · left") : String(localized: "Target · left")
            }
            return fromLeft ? String(localized: "Target · right") : String(localized: "Source · right")
        }
        if side == .left { return active == .left ? String(localized: "Active · left") : String(localized: "Left") }
        return active == .right ? String(localized: "Active · right") : String(localized: "Right")
    }
}

/// Plain Return remains a newline in the draft and confirms a single argument.
/// Events belonging to an input method or a sheet stay with that responder.
final class CopilotTextView: LiteralTextView {
    var changed: ((String) -> Void)?
    var submit: (() -> Void)?
    var leave: (() -> Void)?
    var switchPanel: (() -> Void)?
    var focusToken: UUID?
    var argumentAction: CopilotAction?
    private let inputUndo = UndoManager()
    override var undoManager: UndoManager? { inputUndo }

    override func didChangeText() {
        super.didChangeText()
        if !hasMarkedText() { changed?(string) }
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if argumentAction != nil, let replacementString,
           replacementString.rangeOfCharacter(from: .newlines.union(.controlCharacters)) != nil { return false }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    static func isSubmit(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, argument: Bool = false) -> Bool {
        guard keyCode == 36 || keyCode == 76 else { return false }
        let keys = modifiers.intersection([.command, .option, .shift, .control])
        return keys == .command || (argument && keys.isEmpty)
    }

    private var ownsKeyboard: Bool {
        guard let window else { return false }
        return window.isKeyWindow && window.firstResponder === self && window.attachedSheet == nil && !hasMarkedText()
    }

    private func handleSubmit(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              Self.isSubmit(keyCode: event.keyCode, modifiers: event.modifierFlags, argument: argumentAction != nil),
              ownsKeyboard else { return false }
        if !event.isARepeat { submit?() }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleSubmit(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !handlePanelSwitch(event) && !handleSubmit(event) { super.keyDown(with: event) }
    }

    func handlePanelSwitch(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, Self.isPanelSwitch(keyCode: event.keyCode, modifiers: event.modifierFlags),
              ownsKeyboard, let switchPanel else { return false }
        if !event.isARepeat { switchPanel() }
        return true
    }

    static func isPanelSwitch(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        keyCode == 48 && modifiers.isDisjoint(with: [.command, .option, .control])
    }

    override func cancelOperation(_ sender: Any?) {
        guard ownsKeyboard else { super.cancelOperation(sender); return }
        leave?()
    }

    func requestFocus(_ token: UUID) {
        guard focusToken != token else { return }
        focusToken = token
        DispatchQueue.main.async { [weak self] in
            guard let self, self.focusToken == token, let window = self.window, window.isKeyWindow,
                  window.attachedSheet == nil else { return }
            window.makeFirstResponder(self)
            if self.argumentAction != nil && !self.hasMarkedText() { self.selectAll(nil) }
        }
    }
}

private struct CopilotInput: NSViewRepresentable {
    @Binding var text: String
    let focusToken: UUID
    let busy: Bool
    let argumentAction: CopilotAction?
    let submit: () -> Void
    let leave: () -> Void
    let switchPanel: () -> Void

    static func prompt(for action: CopilotAction?) -> String {
        switch action {
        case .newFolder: return String(localized: "Folder name")
        case .markMask: return String(localized: "Filename pattern")
        default: return String(localized: "Question or command…")
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = CopilotTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 46))
        view.drawsBackground = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.allowsUndo = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width, .height]
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 3, height: 7)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CopilotTextView else { return }
        let changedField = view.argumentAction != argumentAction
        view.argumentAction = argumentAction
        view.setAccessibilityLabel(Self.prompt(for: argumentAction))
        view.isEditable = !busy
        view.changed = { if !busy { text = $0 } }
        view.submit = submit
        view.leave = leave
        view.switchPanel = switchPanel
        if changedField || (!view.hasMarkedText() && !view.string.utf8.elementsEqual(text.utf8)) {
            // A previous prompt's undo stack must not edit a new folder name.
            view.undoManager?.removeAllActions()
            view.string = text
            view.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        view.requestFocus(focusToken)
    }
}
