// Guided first-launch tour (onboarding) and the sheet guard for panel
// commands, split out of AppViewModel.swift (file split).
import AppKit

extension AppViewModel {
    private static let onboardDefaultsKey = "SudoCommander.didOnboard"

    // MARK: - Sheet guard

    /// `true` while one of the app's own sheets is open: help, the source viewer or editor, the rich-document or PDF viewer, the inspector, Connect to Server or Synchronize.
    ///
    /// The tour must not start then: its overlay would sit behind the sheet,
    /// and the tour keys would not reach the `KeyEventCatcher`. The menu bar
    /// disables the tour item and the file and panel commands with it.
    var hasActiveModal: Bool {
        showHelp
            || sourceViewerRequest != nil
            || richDocViewerRequest != nil
            || pdfViewerRequest != nil
            || inspectorRequest != nil
            || connectServerRequest != nil
            || copilotRenameRequest != nil
            || copilotAnalysis != nil
            || syncRequest != nil
            || isColumnNavigatorOpen
    }

    /// `true` while a sheet covers the panels: one of the app's sheets (`hasActiveModal`) or an alert.
    ///
    /// File and panel commands are refused then. Menu shortcuts still reach
    /// the app with a sheet in front. Without this guard, ⌘3 would switch the
    /// open F4 editor to read-only, losing its changes, and ⌘W would close a
    /// panel tab behind the sheet. Checking `attachedSheet` across all windows
    /// keeps the guard active even if focus moves to the About window.
    var commandsBlockedBySheet: Bool {
        hasActiveModal
            || NSApp?.keyWindow?.sheetParent != nil
            || NSApp?.windows.contains(where: { $0.attachedSheet != nil }) == true
    }

    /// The tour covers the panels but needs its own Return, Backspace and Escape events.
    /// Keep it out of the sheet guard, which runs before those keys are dispatched.
    var panelCommandsDisabled: Bool { hasActiveModal || onboardingStepIndex != nil }

    /// View settings and reload are available with an open sheet (G28).
    /// Only the guided tour temporarily freezes these controls.
    var viewCommandsDisabled: Bool { onboardingStepIndex != nil }

    /// Runs a menu command that acts on the panels, unless a sheet or the tour covers them.
    ///
    /// The menu items are also `.disabled` then, but SwiftUI menu shortcuts
    /// can fire despite `.disabled`. `perform(_:)` and `handleKey(_:)` make the
    /// same check themselves.
    func panelCommand(_ command: () -> Void) {
        guard onboardingStepIndex == nil, !commandsBlockedBySheet else { return }
        command()
    }

    // MARK: - Guided tour (onboarding)

    /// Starts the tour on the first app launch (once; remembered in UserDefaults).
    ///
    /// A short delay lets the window and the element anchors appear first.
    func startOnboardingIfFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: Self.onboardDefaultsKey),
              onboardingStepIndex == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.onboardingStepIndex == nil,
                  !self.commandsBlockedBySheet,
                  !UserDefaults.standard.bool(forKey: Self.onboardDefaultsKey) else { return }
            self.onboardingStepIndex = 0
            // Keyboard control (Return/Esc/Backspace) needs the
            // KeyEventCatcher as first responder — otherwise only the
            // mouse buttons work. Explicitly reclaim focus.
            self.focusCommander()
        }
    }

    /// Starts the tour from the menu ("Help → Guided Tour").
    ///
    /// Does nothing while a sheet is open or the tour is already running.
    func startOnboarding() {
        guard onboardingStepIndex == nil, !commandsBlockedBySheet else { return }
        onboardingStepIndex = 0
        focusCommander()
    }

    /// Shows the next tour step, or ends the tour after the last one.
    func onboardingNext() {
        guard let i = onboardingStepIndex else { return }
        if i + 1 < OnboardingTour.steps.count { onboardingStepIndex = i + 1 }
        else { finishOnboarding() }
    }

    /// Shows the previous tour step.
    func onboardingBack() {
        guard let i = onboardingStepIndex, i > 0 else { return }
        onboardingStepIndex = i - 1
    }

    /// Ends the tour and remembers that it already ran.
    func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: Self.onboardDefaultsKey)
        onboardingStepIndex = nil
    }
}
