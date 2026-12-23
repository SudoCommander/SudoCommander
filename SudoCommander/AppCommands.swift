import SwiftUI
import AppKit

/// The app's menu bar commands.
///
/// The file commands (F3–F8, archives, checksum, links, terminal, tabs, F10)
/// live in the system File menu, the clipboard commands in the Edit menu and
/// the display commands in the View menu. Compare/sync, search and Go to
/// Folder sit in a "Commands" menu, as in Total Commander. "Selection" and
/// "Language" are menus of their own.
struct AppCommands: Commands {
    @ObservedObject var appModel: AppViewModel
    @ObservedObject var copilot: CopilotSession
    @ObservedObject var languageManager: LanguageManager
    @ObservedObject var appearanceManager: AppearanceManager

    static func deleteTitle(panel: PanelViewModel, functionKey: Bool) -> String {
        if panel.usesDeleteLabel {
            return functionKey ? String(localized: "F8 Delete") : String(localized: "Delete")
        }
        return functionKey ? String(localized: "F8 Move to Trash") : String(localized: "Move to Trash")
    }

    var body: some Commands {
        // File menu, first group: tabs and the file commands. Replacing
        // `.newItem` also removes SwiftUI's "New Window". The group is disabled
        // while the guided tour or one of the app's sheets covers the panels.
        // The actions check again in case a disabled shortcut still fires.
        CommandGroup(replacing: .newItem) {
            Group {
                Button { appModel.handleKey(.newTab) } label: { Label("New Tab", systemImage: "plus.rectangle") }
                    .keyboardShortcut("t", modifiers: [.command])
                Divider()
                Button { appModel.perform(.view) } label: { Label("F3 View", systemImage: "eye") }
                    .keyboardShortcut("3", modifiers: [.command])
                Button { appModel.perform(.inspect) } label: { Label("Hex/Text View (⇧F3)", systemImage: "doc.text.magnifyingglass") }
                Button { appModel.perform(.edit) } label: { Label("F4 Edit", systemImage: "square.and.pencil") }
                    .keyboardShortcut("4", modifiers: [.command])
                Divider()
                Button { appModel.perform(.copy) } label: { Label("F5 Copy", systemImage: "doc.on.doc") }
                    .keyboardShortcut("5", modifiers: [.command])
                Button { appModel.perform(.moveOrRename) } label: { Label("F6 Move/Rename", systemImage: "arrow.right.square") }
                    .keyboardShortcut("6", modifiers: [.command])
                Button { appModel.perform(.newFolder) } label: { Label("F7 New Folder", systemImage: "folder.badge.plus") }
                    .keyboardShortcut("7", modifiers: [.command])
                Menu {
                    ForEach(FileTemplate.allCases, id: \.self) { template in
                        Button { appModel.panelCommand { appModel.createFromTemplate(template) } } label: {
                            Label(template.menuTitle, systemImage: template.symbolName)
                        }
                    }
                } label: { Label("New File", systemImage: "doc.badge.plus") }
                DeleteMenuButton(panel: appModel.activePanel, functionKey: true) { appModel.perform(.trash) }
                    .keyboardShortcut("8", modifiers: [.command])
                Divider()
                Button { appModel.perform(.packArchive) } label: { Label("Compress (ZIP) …", systemImage: "archivebox") }
                Button { appModel.perform(.extractArchive) } label: { Label("Extract", systemImage: "shippingbox") }
                Divider()
                Button { appModel.panelCommand { appModel.computeChecksums() } } label: {
                    Label("SHA-256 Checksum …", systemImage: "number.circle")
                }
                Button { appModel.panelCommand { appModel.createLinks(.symbolicLink) } } label: {
                    Label("Create Symbolic Link in Other Panel", systemImage: "link")
                }
                Button { appModel.panelCommand { appModel.createLinks(.alias) } } label: {
                    Label("Create Alias in Other Panel", systemImage: "arrowshape.turn.up.right")
                }
                Divider()
                Button { appModel.perform(.terminalHere) } label: { Label("Open Terminal Here", systemImage: "terminal") }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
            }
            .disabled(appModel.panelCommandsDisabled)
        }
        // File menu, second group: Close Tab, Close Window and Quit. Replacing
        // `.saveItem` removes the system "Close" item, which would otherwise
        // take ⌘W and close the window; Close Window moves to ⇧⌘W.
        CommandGroup(replacing: .saveItem) {
            Button { appModel.handleKey(.closeTab) } label: { Label("Close Tab", systemImage: "xmark.rectangle") }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(appModel.panelCommandsDisabled)
            Button { NSApp.keyWindow?.performClose(nil) } label: { Label("Close Window", systemImage: "xmark.square") }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            // ⌘0 is context-sensitive: resets zoom while a viewer sheet is open,
            // otherwise triggers Quit. Stay enabled for viewer sheets because a
            // disabled menu item still swallows ⌘0 before the sheet sees it.
            Button { appModel.performQuitOrZoomResetCommand() } label: { Label("F10 Quit", systemImage: "power") }
                .keyboardShortcut("0", modifiers: [.command])
                .disabled(appModel.hasActiveModal && !appModel.hasZoomableViewerOpen)
        }
        // Standard About panel, but the version line shows the release
        // stage ("0.8.0 beta"); the default item shows only the number.
        CommandGroup(replacing: .appInfo) {
            Button("About SudoCommander") { appModel.showAboutPanel() }
        }
        // Edit menu: Cut, Copy, Paste and Select All go to the responder chain
        // first, so a focused text field (path editor, search field) handles
        // its text as usual. Only if no responder takes the action do they act
        // on files.
        CommandGroup(replacing: .pasteboard) {
            Button {
                if !NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) {
                    appModel.handleKey(.clipboardCut)
                }
            } label: { Label("Cut", systemImage: "scissors") }
            .keyboardShortcut("x", modifiers: [.command])
            Button {
                if !NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) {
                    appModel.handleKey(.clipboardCopy)
                }
            } label: { Label("Copy", systemImage: "doc.on.doc") }
            .keyboardShortcut("c", modifiers: [.command])
            Button {
                if !NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) {
                    appModel.handleKey(.clipboardPaste)
                }
            } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            .keyboardShortcut("v", modifiers: [.command])
            Button {
                // A focused text field selects its text; the text system needs
                // this menu item for ⌘A. Otherwise the file list toggles
                // between all marked and none.
                if !NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) {
                    appModel.handleKey(.selectAll)
                }
            } label: { Label("Select All", systemImage: "checkmark.circle") }
            .keyboardShortcut("a", modifiers: [.command])
            Divider()
            // ⌘⌫ (Finder standard). Bare ⌫ is the commander's "up one
            // folder" — a plain-⌫ menu equivalent would double-bind the key.
            // A focused text view gets ⌘⌫ as "delete to the beginning of the
            // line" first (`deleteShortcut`). Not disabled while a sheet is
            // open: a disabled item would still swallow the key there.
            DeleteMenuButton(panel: appModel.activePanel, functionKey: false) {
                appModel.deleteShortcut(firstResponder: NSApp.keyWindow?.firstResponder)
            }
            .keyboardShortcut(.delete, modifiers: [.command])
            .disabled(appModel.onboardingStepIndex != nil)
        }
        // View menu: display settings, above the system's toolbar and
        // full-screen items.
        CommandGroup(before: .toolbar) {
            Button { appModel.toggleHiddenFiles() } label: { Label("Show Hidden Files", systemImage: "eye.slash") }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(appModel.viewCommandsDisabled)
            Picker(selection: Binding(get: { appearanceManager.current },
                                      set: { appearanceManager.setAppearance($0) })) {
                ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
            } label: { Label("Appearance", systemImage: "circle.lefthalf.filled") }
            Button { appModel.reloadActivePanel() } label: { Label("Reload Active Panel", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(appModel.viewCommandsDisabled)
            Divider()
        }
        CommandMenu("Commands") {
            Button {
                appModel.panelCommand { copilot.toggle(appModel) }
            } label: { Label("Copilot", systemImage: "sparkles") }
            .keyboardShortcut("p", modifiers: [.control, .shift])
            .disabled(appModel.panelCommandsDisabled)
            Divider()
            Group {
                Button { appModel.perform(.compareDirectories) } label: {
                    Label("Compare Directories", systemImage: "arrow.left.arrow.right")
                }
                .keyboardShortcut("\\", modifiers: [.command])
                Button { appModel.panelCommand { appModel.compareDirectoriesDeep() } } label: {
                    Label("Compare Directories (Verify Content)", systemImage: "arrow.left.arrow.right.circle")
                }
                .keyboardShortcut("\\", modifiers: [.command, .shift])
                Button { appModel.perform(.synchronizeDirectories) } label: {
                    Label("Synchronize Directories …", systemImage: "arrow.triangle.2.circlepath")
                }
                .keyboardShortcut("\\", modifiers: [.command, .option])
            }
            .disabled(appModel.panelCommandsDisabled)
            Divider()
            Button {
                // Cmd-F is context-sensitive: a viewer's find bar while a
                // viewer sheet is open, otherwise the panel search.
                appModel.performSearchCommand()
            } label: { Label("Search", systemImage: "magnifyingglass") }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(appModel.onboardingStepIndex != nil)
            // ⌥F7 has no menu key equivalent: like every F-key it goes through
            // the KeyEventCatcher (see its function-key monitor).
            Group {
                Button { appModel.panelCommand { appModel.findTextInFiles() } } label: {
                    Label("Search File Contents (⌥F7)", systemImage: "doc.text.magnifyingglass")
                }
                Divider()
                Button { appModel.panelCommand { appModel.pathEditRequest += 1 } } label: {
                    Label("Go to Folder …", systemImage: "folder")
                }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
            }
            .disabled(appModel.panelCommandsDisabled)
        }
        // No keyboardShortcut: a plain "+" menu equivalent would also
        // fire while typing in the search field. The keys go through
        // the KeyEventCatcher, which leaves text fields alone.
        CommandMenu("Selection") {
            Group {
                Button { appModel.panelCommand { appModel.markByPattern(select: true) } } label: {
                    Label("Select by Pattern … (+)", systemImage: "plus.circle")
                }
                Button { appModel.panelCommand { appModel.markByPattern(select: false) } } label: {
                    Label("Deselect by Pattern … (-)", systemImage: "minus.circle")
                }
                Button { appModel.panelCommand { appModel.invertMarks() } } label: {
                    Label("Invert Selection (*)", systemImage: "arrow.triangle.swap")
                }
                Button { appModel.panelCommand { appModel.markSameExtension() } } label: {
                    Label("Select Same Extension (⌥+)", systemImage: "doc.on.doc")
                }
            }
            .disabled(appModel.panelCommandsDisabled)
        }
        CommandGroup(replacing: .help) {
            // F1 goes through the KeyEventCatcher like the other
            // function keys. ⌘? is macOS's own shortcut for the Help
            // menu (it opens the menu with this item listed), so an app
            // item on ⌘? never fires — verified on macOS 14 and 26.
            Button { appModel.panelCommand { appModel.showHelp = true } } label: {
                Label("SudoCommander Help (F1)", systemImage: "questionmark.circle")
            }
            .disabled(appModel.panelCommandsDisabled)
            Button { appModel.startOnboarding() } label: { Label("Guided Tour", systemImage: "sparkles") }
                // Don't start the tour while a sheet is open (the overlay
                // would sit behind it) or if it's already running.
                .disabled(appModel.panelCommandsDisabled)
            Divider()
            Group {
                ForEach(FeedbackTopic.allCases) { topic in
                    Button { appModel.panelCommand { appModel.feedbackTopic = topic } } label: {
                        Label(topic.title + "…", systemImage: topic.symbol)
                    }
                }
                Divider()
                Button {
                    appModel.panelCommand {
                        if !NSWorkspace.shared.open(FeedbackTopic.project) {
                            appModel.statusMessage = String(localized: "Could not open GitHub in your browser.")
                        }
                    }
                } label: {
                    Label("Open GitHub Project", systemImage: "safari")
                }
            }
            .disabled(appModel.panelCommandsDisabled)
        }
        CommandMenu("Language") {
            ForEach(AppLanguage.allCases) { language in
                Button {
                    guard !appModel.commandsBlockedBySheet, !appModel.isFileOperationActive else { return }
                    Task { @MainActor in
                        let result = await languageManager.setLanguage(language) {
                            !appModel.commandsBlockedBySheet && !appModel.isFileOperationActive &&
                                NSApp.windows.allSatisfy { $0.attachedSheet == nil }
                        }
                        if let note = result.note { appModel.statusMessage = note }
                    }
                } label: {
                    HStack {
                        Text(language.displayName)
                        if languageManager.current == language {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(languageManager.isSwitching || appModel.hasActiveModal || appModel.isFileOperationActive)
            }
        }
    }
}

/// Selection changes inside the same tab also change the applicable volume.
private struct DeleteMenuButton: View {
    @ObservedObject var panel: PanelViewModel
    let functionKey: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(AppCommands.deleteTitle(panel: panel, functionKey: functionKey), systemImage: "trash")
        }
    }
}
