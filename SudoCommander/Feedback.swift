import AppKit
import SwiftUI

/// The entire set of device details allowed in a feedback link.
struct FeedbackContext {
    let version: String
    let system: String

    @MainActor static var current: Self {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return Self(version: AppViewModel.displayVersion, system: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    }
}

enum FeedbackTopic: String, CaseIterable, Identifiable {
    case bug, feature, question, knownIssues, security
    var id: String { rawValue }
    static let project = URL(string: "https://github.com/SudoCommander/SudoCommander")!

    var title: String {
        switch self {
        case .bug: return String(localized: "Report a Bug")
        case .feature: return String(localized: "Suggest an Improvement")
        case .question: return String(localized: "Ask a Question")
        case .knownIssues: return String(localized: "Known Issues")
        case .security: return String(localized: "Report a Vulnerability")
        }
    }

    var symbol: String {
        switch self {
        case .bug: return "ladybug"
        case .feature: return "lightbulb"
        case .question: return "bubble.left"
        case .knownIssues: return "list.bullet.rectangle"
        case .security: return "lock.shield"
        }
    }

    /// The form IDs match .github/ISSUE_TEMPLATE. No issue body or file context is sent.
    func url(_ context: FeedbackContext) -> URL? {
        switch self {
        case .knownIssues: return Self.project.appendingPathComponent("blob/main/ISSUES.md")
        case .security: return Self.project.appendingPathComponent("blob/main/SECURITY.md")
        case .bug, .feature, .question:
            var parts = URLComponents(url: Self.project.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
            var fields = [URLQueryItem(name: "template", value: rawValue + ".yml")]
            if self == .bug {
                fields.append(URLQueryItem(name: "app_version", value: context.version))
                fields.append(URLQueryItem(name: "macos_version", value: context.system))
            }
            parts?.queryItems = fields
            return parts?.url
        }
    }

    /// An alternative for testers without repository access. Copying is always explicit.
    func template(_ context: FeedbackContext) -> String? {
        let lines: [String]
        switch self {
        case .bug:
            lines = ["SudoCommander \(context.version) · macOS \(context.system)",
                     String(localized: "Steps to reproduce"), String(localized: "What did you expect?"),
                     String(localized: "What happened instead?")]
        case .feature:
            lines = [String(localized: "What are you trying to do?"), String(localized: "How could SudoCommander help?")]
        case .question:
            lines = [String(localized: "What would you like to know?"), String(localized: "What have you tried?")]
        case .security, .knownIssues:
            return nil
        }
        return ([title] + lines).joined(separator: "\n\n")
    }
}

/// Opens GitHub only after an explicit click. The user reviews and submits the issue in the browser.
struct FeedbackSheet: View {
    let topic: FeedbackTopic
    private let context = FeedbackContext.current
    @Environment(\.dismiss) private var dismiss
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(topic.title, systemImage: topic.symbol)
                .font(.title2.weight(.semibold))
            switch topic {
            case .knownIssues:
                knownIssues
            case .security:
                security
            case .bug, .feature, .question:
                form
            }
            if let note {
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                if let template = topic.template(context) {
                    Button("Copy Template") { copy(template) }
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    if let link = topic.url(context), NSWorkspace.shared.open(link) {
                        dismiss()
                    } else {
                        note = String(localized: "Could not open GitHub in your browser.")
                    }
                } label: {
                    Label(buttonTitle, systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 520, alignment: .leading)
    }

    private var buttonTitle: String {
        switch topic {
        case .knownIssues: return String(localized: "Full List on GitHub")
        case .security: return String(localized: "Security Policy on GitHub")
        default: return String(localized: "Open GitHub Form")
        }
    }

    @ViewBuilder private var form: some View {
        if topic == .bug {
            Text("Opening the form shares these two versions with GitHub.")
            Text(verbatim: "SudoCommander \(context.version) · macOS \(context.system)")
                .fontWeight(.medium)
                .textSelection(.enabled)
        }
        Text("Review before submitting. Issues may become public. Omit private data. Report security issues separately.")
        Text("No repository access? Copy the template, fill it in and send it to the person who gave you the app.")
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var security: some View {
        Text("Keep security details out of GitHub issues. Use “Report a vulnerability” on GitHub when private reporting is available.")
        Text("If the form is unavailable, ask whoever gave you the app for a confidential contact before sharing details.")
        Text("Use test data. Never include passwords, keys or personal files.")
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var knownIssues: some View {
        Text("Before moving folders between volumes, stop other apps from writing to them. If in doubt, copy first and verify the result.")
        Text("Some Copilot actions need overwrite protection. If an exFAT drive refuses the action, use an APFS folder.")
        Text("File operations have no general Undo. On servers and drives without Trash, deletion is permanent.")
        Text("You need repository access to see the full list while the project is private.")
            .foregroundStyle(.secondary)
    }

    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        note = board.setString(text, forType: .string)
            ? String(localized: "Template copied. Paste it into your message to fill it in.")
            : String(localized: "Could not copy the template.")
    }
}
