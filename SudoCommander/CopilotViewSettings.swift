import SwiftUI

/// Shared chooser for the sidebar and the connection settings. The active
/// model uses its service-provided display name instead of a raw ChatGPT slug.
struct CopilotModelChoice: View {
    @EnvironmentObject private var copilot: CopilotSession
    var openSettings: (() -> Void)?

    var body: some View {
        if copilot.accountPending && copilot.loadingConnection {
            Text("Loading ChatGPT account…")
                .foregroundStyle(Color.themeInfoText)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if copilot.accountPending {
            VStack(alignment: .leading, spacing: 4) {
                Button { copilot.loadChatGPTAccount() } label: {
                    Label("Load ChatGPT Account", systemImage: "person.crop.circle")
                }
                .disabled(copilot.busy)
                Text("Local commands work without Keychain access.")
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            modelChooser
        }
    }

    private var modelChooser: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(copilot.models, id: \.self) { model in
                        Button {
                            copilot.model = model
                        } label: {
                            if copilot.model == model {
                                Label(copilot.modelLabel(model), systemImage: "checkmark")
                            } else {
                                Text(verbatim: copilot.modelLabel(model))
                            }
                        }
                    }
                } label: {
                    if copilot.model.isEmpty {
                        Text("Choose Model")
                    } else {
                        Text(verbatim: copilot.modelLabel(copilot.model))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .disabled(copilot.models.isEmpty)
                .accessibilityLabel("Model")
                Button { copilot.refreshModels() } label: {
                    Label("Refresh Models", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Refresh Models")
            }
            .disabled(copilot.busy || needsSetup)
            if let openSettings, copilot.model.isEmpty || needsSetup {
                Button(action: openSettings) {
                    if copilot.provider == .chatGPT && needsSetup {
                        Text("Open Settings to sign in")
                    } else {
                        Text("Open Settings to configure a model")
                    }
                }
                .buttonStyle(.link)
                .disabled(copilot.busy)
            }
            if copilot.provider == .chatGPT, copilot.activeAccount?.canUsePlan == true {
                HStack {
                    Text("Uses your ChatGPT plan.")
                    Spacer(minLength: 4)
                    CopilotUsageLink()
                }
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
            } else if openSettings != nil, copilot.provider == .api,
                      let address = try? CopilotEndpoint(.api, address: copilot.endpoint),
                      let host = address.base.host {
                Label(host, systemImage: "network")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(host)
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
            }
        }
    }

    private var needsSetup: Bool {
        (copilot.provider == .chatGPT && copilot.activeAccount?.canUsePlan != true)
            || (copilot.provider == .api && !copilot.hasAPIKey)
    }
}

private struct CopilotUsageLink: View {
    var body: some View {
        if let url = URL(string: "https://chatgpt.com/settings/usage") {
            Link("Manage usage", destination: url)
                .foregroundStyle(Color.themeAccentText)
        }
    }
}

/// The one-time usage notice may arrive while the settings sheet is still
/// open. Display it in that sheet, rather than stacking a second one over it.
struct CopilotWelcome: View {
    @EnvironmentObject private var copilot: CopilotSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("ChatGPT is connected")
                .font(.title2.weight(.semibold))
            Text("Model requests in SudoCommander count toward the usage limits of your ChatGPT plan.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Local commands work without ChatGPT. You can switch accounts or sign out in Copilot Settings.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.themeInfoText)
            HStack {
                CopilotUsageLink()
                Spacer()
                Button("Got it") { copilot.dismissWelcome() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

struct CopilotViewSettings: View {
    @EnvironmentObject private var copilot: CopilotSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if copilot.showWelcome {
            CopilotWelcome()
        } else {
            VStack(spacing: 0) {
                HStack {
                    Label("Copilot Settings", systemImage: "gearshape")
                        .font(.title3.weight(.semibold))
                    Spacer()
                    if copilot.busy { ProgressView().controlSize(.small) }
                }
                .padding()
                Divider()
                Form {
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle(isOn: $copilot.directMode) {
                            Label("Direct mode", systemImage: "bolt.fill")
                        }
                        .toggleStyle(.switch)
                        .disabled(copilot.busy)
                        Text("Local copies and ZIPs start on submit. Moves, copy conflicts and model suggestions still need confirmation.")
                            .font(.callout)
                            .foregroundStyle(Color.themeInfoText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker("Provider", selection: $copilot.provider) {
                        ForEach(CopilotProvider.allCases, id: \.self) { provider in
                            Text(verbatim: provider.title).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(copilot.busy)
                    switch copilot.provider {
                    case .offline:
                        Text("Local commands work without a model. No requests are sent.")
                    case .chatGPT:
                        if !copilot.accountPending { chatGPT }
                    case .api, .local:
                        connection
                    }
                    if copilot.provider != .offline {
                        Section {
                            CopilotModelChoice()
                            if copilot.provider != .chatGPT {
                                TextField("Model ID", text: $copilot.model)
                                    .disabled(copilot.busy)
                                    .autocorrectionDisabled()
                            }
                        } header: {
                            if copilot.accountPending { Text("Account") } else { Text("Model") }
                        }
                    }
                    CopilotAnalysisSettings(analysis: copilot.analysis)
                        .disabled(copilot.busy)
                }
                .formStyle(.grouped)
                Divider()
                HStack {
                    if !copilot.notice.isEmpty {
                        Text(verbatim: copilot.notice)
                            .foregroundStyle(Color.themeInfoText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if copilot.busy {
                        Button("Cancel") { copilot.cancel() }
                            .keyboardShortcut(.cancelAction)
                    } else {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
                .padding()
            }
            .frame(width: 560, height: 565)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var chatGPT: some View {
        Section("Account") {
            if !copilot.accounts.isEmpty {
                Menu {
                    ForEach(copilot.accounts, id: \.id) { account in
                        Button { copilot.selectAccount(account) } label: {
                            if copilot.activeAccount?.id == account.id {
                                Label(account.label, systemImage: "checkmark")
                            } else {
                                Text(verbatim: account.label)
                            }
                        }
                    }
                    Divider()
                    Button("Add Account…") { copilot.addAccount() }
                } label: {
                    if let label = copilot.accountLabel {
                        Text(verbatim: label).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Choose Account")
                    }
                }
            }
            if let account = copilot.activeAccount, account.signedIn {
                if !account.canUsePlan {
                    Text("This account does not allow model requests. Choose another account or sign in again.")
                        .foregroundStyle(Color.themeWarningText)
                }
                Button("Sign Out") { copilot.signOut() }
            }
            if copilot.activeAccount?.canUsePlan != true {
                CopilotSignInButton()
            }
        }
        .disabled(copilot.busy)
    }

    private var connection: some View {
        Section("Connection") {
            TextField("Base URL", text: $copilot.endpoint)
                .autocorrectionDisabled()
            if copilot.provider == .local {
                Text("Use an OpenAI-compatible service on this Mac. The API key is optional.")
                    .foregroundStyle(Color.themeInfoText)
                    .font(.callout)
            } else {
                Text("API requests use separate billing. Leave the key blank to use a key saved for this exact HTTPS address.")
                    .foregroundStyle(Color.themeInfoText)
                    .font(.callout)
            }
            CopilotKeyEditor(provider: copilot.provider, endpoint: copilot.endpoint)
                .id(copilot.provider.rawValue + "|" + copilot.endpoint)
        }
        .disabled(copilot.busy)
    }
}

private struct CopilotSignInButton: View {
    @EnvironmentObject private var copilot: CopilotSession
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button { copilot.signIn() } label: {
            Text("Continue with ChatGPT")
                .font(.body.weight(.medium))
                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 36)
                .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(copilot.busy)
    }
}

/// Keep pending credentials in the secure editor alone. A different service
/// or address gets a fresh editor, even if a key was pasted moments earlier.
private struct CopilotKeyEditor: View {
    @EnvironmentObject private var copilot: CopilotSession
    @State private var key = ""
    let provider: CopilotProvider
    let endpoint: String

    var body: some View {
        SecureField("API key", text: $key)
        if copilot.hasAPIKey {
            Label("Key saved for this address in Keychain", systemImage: "key")
                .foregroundStyle(Color.themeInfoText)
                .font(.callout)
        }
        HStack {
            if copilot.hasAPIKey {
                Button("Remove Key", role: .destructive) {
                    guard stillCurrent else { return }
                    key = ""
                    copilot.forgetKey()
                }
            }
            Spacer()
            Button("Save Connection") {
                guard stillCurrent else { return }
                copilot.saveConnection(key: key)
                key = ""
            }
            .disabled(!stillCurrent)
        }
    }

    private var stillCurrent: Bool {
        !copilot.busy && copilot.provider == provider && copilot.endpoint.utf8.elementsEqual(endpoint.utf8)
    }
}
