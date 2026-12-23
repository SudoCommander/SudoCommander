import SwiftUI

/// Request for the "Connect to Server …" sheet.
struct ConnectServerRequest: Identifiable {
    let id = UUID()
    /// The panel that shows the server after connecting.
    let side: PanelSide
}

/// Connect dialog (⌘K) for SSH servers and SMB shares.
///
/// It offers the host aliases from `~/.ssh/config` or takes a typed address; a typed address wins.
/// SMB addresses (`smb://…`, `//host/share`, a bare IPv4 address) go to `AppViewModel.openSMB`.
/// Every other address (`myserver`, `user@host`, `user@host:/path`) goes to `AppViewModel.openRemote`.
/// The connection opens in the panel of `request.side`.
struct ConnectServerSheet: View {
    @EnvironmentObject private var appModel: AppViewModel
    let request: ConnectServerRequest
    @Environment(\.dismiss) private var dismiss

    /// UserDefaults key of the last used address, kept across app launches.
    static let lastAddressKey = "SudoCommander.LastConnectAddress"

    private let aliases: [String] = SSHConfigParser.hostAliases()
    @State private var selectedAlias: String = ""
    @State private var manualAddress = ConnectServerSheet.lastAddress()
    @FocusState private var manualFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Connect to Server / Network Drive", systemImage: "network")
                .font(.title3.weight(.semibold))

            if !aliases.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("From your SSH configuration")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Host", selection: $selectedAlias) {
                        Text("– please select –").tag("")
                        ForEach(aliases, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .onChange(of: selectedAlias) { _, chosen in
                        if !chosen.isEmpty { manualAddress = "" }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Or enter an address")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("SSH: myserver · user@host:/path   —   SMB: smb://192.168.178.78 · //host/share", text: $manualAddress)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .focused($manualFocused)
                    .onSubmit(connect)
            }

            Text("SSH uses your ~/.ssh/config (key/agent). macOS mounts SMB/network drives — sign-in goes through the system dialog. No passwords are stored in the app.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedAlias.isEmpty
                              && manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 470)
        // Focus the field when an address is remembered or no aliases exist.
        // The user can then press Return at once or edit the address.
        .onAppear { manualFocused = !manualAddress.isEmpty || aliases.isEmpty }
    }

    private func connect() {
        // A typed password is dropped first: nothing below parses, shows or
        // stores it.
        if !manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let manual = Self.validAddress(manualAddress) else {
                appModel.statusMessage = String(localized: "Invalid server address")
                return
            }
            Self.rememberLastAddress(manual)
            // Check SMB first (smb://, //host/share, bare IPv4). RemoteLocation
            // would take `smb://…` for the SSH host "smb".
            if let smbURL = SMBLocation.parseInput(manual) {
                appModel.openSMB(smbURL: smbURL, side: request.side)
            } else if let url = RemoteLocation.parseUserInput(manual),
                      let host = RemoteLocation.endpoint(for: url) {
                let path = RemoteLocation.remotePath(for: url)
                appModel.openRemote(host: host, path: path.isEmpty ? nil : path, side: request.side)
            } else {
                // Not a host:path address: pass the input as host, alias or
                // user@host; the panel opens its home directory.
                appModel.openRemote(host: manual, path: nil, side: request.side)
            }
        } else if !selectedAlias.isEmpty {
            Self.rememberLastAddress(selectedAlias)
            appModel.openRemote(host: selectedAlias, path: nil, side: request.side)
        }
        dismiss()
    }

    /// Remembers the address for the next ⌘K, without a typed password.
    ///
    /// - Parameters:
    ///   - address: The address as typed or chosen.
    ///   - defaults: The store; tests pass their own suite.
    static func rememberLastAddress(_ address: String, in defaults: UserDefaults = .standard) {
        if let safe = validAddress(address) { defaults.set(safe, forKey: lastAddressKey) }
        else { defaults.removeObject(forKey: lastAddressKey) }
    }

    /// Migrate only our own preference before a prior value reaches the field.
    static func lastAddress(in defaults: UserDefaults = .standard) -> String {
        guard let raw = defaults.string(forKey: lastAddressKey) else { return "" }
        let safe = validAddress(raw)
        if safe != raw { rememberLastAddress(raw, in: defaults) }
        return safe ?? ""
    }

    private static func validAddress(_ raw: String) -> String? {
        guard let value = RemoteLocation.connectionInput(raw) else { return nil }
        if SMBLocation.parseInput(value) != nil || RemoteLocation.parseUserInput(value) != nil { return value }
        guard !value.contains("/"), let url = RemoteLocation.url(host: value, path: ""),
              RemoteLocation.endpoint(for: url) != nil else { return nil }
        return value
    }
}
