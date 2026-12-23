import Darwin
import Foundation
import Security

/// The only account data presented to the UI. Identical email addresses can belong to
/// different workspaces. The registration ID is stable and carries no authentication data.
struct CopilotAccount: Equatable, Sendable, Identifiable {
    let id: String
    let label: String
    let signedIn: Bool
    let canUsePlan: Bool
    fileprivate let sessionID: UUID?
    var analysisSession: String { sessionID?.uuidString ?? "" }

    init(id: String, label: String, signedIn: Bool = true, canUsePlan: Bool = true, sessionID: UUID? = nil) {
        self.id = id
        self.label = label
        self.signedIn = signedIn
        self.canUsePlan = canUsePlan
        self.sessionID = sessionID
    }
}

/// Use the local macOS keychain. Never fall back to preferences, a file or a synchronizable item.
enum CopilotKeychain {
    private static func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.sudocommander.SudoCommander.Copilot",
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
    }

    /// Fetch the value and the modification date in one query. A permission
    /// may be tied to the revision without persisting an API key fingerprint.
    static func credential(_ key: String) throws -> (data: Data, revision: String)? {
        var match = query(key)
        match[kSecReturnAttributes as String] = true
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let fields = item as? [String: Any],
              let data = fields[kSecValueData as String] as? Data,
              let date = fields[kSecAttrModificationDate as String] as? Date else { throw CopilotOAuthError.storage }
        return (data, String(date.timeIntervalSinceReferenceDate.bitPattern))
    }

    static func read(_ key: String) throws -> Data? {
        var match = query(key)
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = item as? Data else { throw CopilotOAuthError.storage }
        return value
    }

    static func save(_ data: Data, for key: String) throws {
        var record = query(key)
        let change = [kSecValueData as String: data]
        var status = SecItemUpdate(record as CFDictionary, change as CFDictionary)
        if status == errSecItemNotFound {
            record[kSecValueData as String] = data
            status = SecItemAdd(record as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CopilotOAuthError.storage }
    }

    static func delete(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CopilotOAuthError.storage }
    }
}

struct CopilotOAuthSession: Codable, Sendable {
    let access: String
    let refresh: String?
    let identity: String
    let nonce: String
    let scopes: Set<String>
    let expires: Date
    let earliestRefresh: Date?

    var permitted: Bool { scopes.isSuperset(of: ["resource.invoke", "chatgpt.tokens.use.direct"]) }
}

struct CopilotOAuthState: Codable, Sendable {
    struct Registration: Codable, Sendable {
        var id = UUID().uuidString
        let client: String
        var subject: String?
        var email: String?
        var sessionID: UUID?
        var session: CopilotOAuthSession?
        var pending: CopilotOAuthSession?

        mutating func clear() {
            session = nil
            pending = nil
            sessionID = nil
        }

        func account(at index: Int) -> CopilotAccount {
            let suffix = email.map { " · " + $0 } ?? ""
            return CopilotAccount(id: id, label: "ChatGPT \(index + 1)" + suffix, signedIn: session != nil,
                                  canUsePlan: session?.permitted == true, sessionID: sessionID)
        }
    }

    var host = "urn:uuid:" + UUID().uuidString.lowercased()
    var registrations: [Registration] = []
    var active: String?
    var revision = UUID()

    var activeAccount: CopilotAccount? {
        guard let index = registrations.firstIndex(where: { $0.id == active }),
              registrations[index].session != nil else { return nil }
        return registrations[index].account(at: index)
    }

    func index(of account: CopilotAccount) throws -> Int {
        guard let index = registrations.firstIndex(where: { $0.id == account.id }),
              registrations[index].sessionID == account.sessionID else { throw CopilotOAuthError.accountChanged }
        return index
    }
}

/// A zero-byte file serializes rotating exchanges across app instances. Keychain
/// operations are atomic individually, not across a read, network request and update.
struct CopilotOAuthStore: Sendable {
    var read: @Sendable () throws -> CopilotOAuthState?
    var save: @Sendable (CopilotOAuthState) throws -> Void
    var acquire: @Sendable () async throws -> (@Sendable () -> Void)

    private static let key = "chatgpt.v1"
    static let local = Self(
        read: {
            guard let data = try CopilotKeychain.read(key) else { return nil }
            guard let state = try? JSONDecoder().decode(CopilotOAuthState.self, from: data) else {
                throw CopilotOAuthError.storage
            }
            return state
        },
        save: { state in
            guard let data = try? JSONEncoder().encode(state) else { throw CopilotOAuthError.storage }
            try CopilotKeychain.save(data, for: key)
        },
        acquire: { try await lock() }
    )

    private static func lock() async throws -> @Sendable () -> Void {
        try Task.checkCancellation()
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CopilotOAuthError.storage
        }
        let directory = support.appendingPathComponent("SudoCommander", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw CopilotOAuthError.storage }
        let path = directory.appendingPathComponent("chatgpt.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw CopilotOAuthError.storage }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFREG else { throw CopilotOAuthError.storage }
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { throw CopilotOAuthError.storage }
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            return { close(descriptor) }
        } catch {
            close(descriptor)
            throw error
        }
    }
}

/// https://developers.openai.com/siwc/token-sharing-open-source/sign-in
/// No browser, keychain access, listener or network activity at initialization.
actor CopilotOAuth {
    typealias Authorize = @Sendable (String, CopilotOAuthState.Registration?) async throws -> CopilotOAuthGrant

    private let store: CopilotOAuthStore
    private let transport: CopilotOAuthTransport
    private let authorize: Authorize

    init(store: CopilotOAuthStore = .local,
         transport: CopilotOAuthTransport = CopilotOAuthTransport(),
         authorize: @escaping Authorize = { try await CopilotOAuthBrowser.authorize(host: $0, previous: $1) }) {
        self.store = store
        self.transport = transport
        self.authorize = authorize
    }

    struct Accounts: Sendable {
        let all: [CopilotAccount]
        let active: CopilotAccount?

        init(_ state: CopilotOAuthState?) {
            all = state?.registrations.enumerated().map { $0.element.account(at: $0.offset) } ?? []
            active = state?.activeAccount
        }

        fileprivate func requireActive() throws -> CopilotAccount {
            guard let active else { throw CopilotOAuthError.signInRequired }
            return active
        }
    }

    /// Both views of the login must describe the same Keychain revision.
    /// Only account metadata leaves the actor. Each call checks the store anew.
    func accounts() throws -> Accounts {
        try Task.checkCancellation()
        return Accounts(try store.read())
    }

    @discardableResult
    func select(_ account: CopilotAccount) async throws -> Accounts {
        let release = try await store.acquire()
        defer { release() }
        var state = try currentState()
        let index = try state.index(of: account)
        guard state.registrations[index].session != nil else { throw CopilotOAuthError.signInRequired }
        guard state.active != account.id else { return Accounts(state) }
        state.active = account.id
        state.revision = UUID()
        try store.save(state)
        return Accounts(state)
    }

    func signIn() async throws -> CopilotAccount {
        try await signInAccounts().requireActive()
    }

    func signIn(for account: CopilotAccount?) async throws -> CopilotAccount {
        try await signInAccounts(for: account).requireActive()
    }

    /// Return the account list from the same locked update as the new login.
    func signInAccounts() async throws -> Accounts {
        let initial = try await preparedState()
        // A signed-out registration still has its original client ID.
        let previous = initial.registrations.firstIndex(where: { $0.id == initial.active }).map {
            initial.registrations[$0].account(at: $0)
        }
        return try await signIn(for: previous, initial: initial)
    }

    /// Passing nil explicitly starts another registration. A failed or cancelled
    /// authorization cannot replace the active account or replace an earlier session.
    func signInAccounts(for account: CopilotAccount?) async throws -> Accounts {
        let initial = try await preparedState()
        return try await signIn(for: account, initial: initial)
    }

    private func signIn(for account: CopilotAccount?, initial: CopilotOAuthState) async throws -> Accounts {
        try Task.checkCancellation()
        let previous = try account.map { initial.registrations[try initial.index(of: $0)] }
        let grant = try await authorize(initial.host, previous)
        let release = try await store.acquire()
        defer { release() }
        var state = try currentState()
        guard initial.host == state.host, initial.revision == state.revision else { throw CopilotOAuthError.accountChanged }
        let index: Int
        if let account {
            index = try state.index(of: account)
            guard state.registrations[index].client == grant.client else { throw CopilotOAuthError.accountChanged }
        } else {
            guard !state.registrations.contains(where: { $0.client == grant.client }) else {
                throw CopilotOAuthError.accountChanged
            }
            // Keep the issued ID for a fresh attempt even if the code exchange fails.
            index = state.registrations.count
            let registration = CopilotOAuthState.Registration(client: grant.client)
            state.registrations.append(registration)
            if state.active == nil { state.active = registration.id }
            try store.save(state)
        }

        let session = try await transport.exchange(grant)
        let verified = try await transport.verify(session, client: grant.client, refresh: false)
        if let subject = previous?.subject, subject != verified.subject { throw CopilotOAuthError.identity }
        try Task.checkCancellation()
        state.registrations[index].session = session
        state.registrations[index].pending = nil
        state.registrations[index].sessionID = UUID()
        state.registrations[index].subject = verified.subject
        state.registrations[index].email = verified.email
        state.active = state.registrations[index].id
        state.revision = UUID()
        try store.save(state)
        return Accounts(state)
    }

    @discardableResult
    func signOut(_ expected: CopilotAccount? = nil) async throws -> Accounts {
        let release = try await store.acquire()
        defer { release() }
        var state = try currentState()
        guard let account = state.activeAccount else { return Accounts(state) }
        if let expected, expected != account { throw CopilotOAuthError.accountChanged }
        let index = try state.index(of: account)
        let registration = state.registrations[index]
        let refresh = (registration.pending ?? registration.session)?.refresh
        // Once revocation starts, always clear local credentials, even on cancellation.
        let confirmed = await transport.revoke(client: registration.client, refresh: refresh)
        state.registrations[index].clear()
        state.revision = UUID()
        try store.save(state)
        if !confirmed { throw CopilotOAuthError.unconfirmedRevocation }
        return Accounts(state)
    }

    func accessToken(for account: CopilotAccount) async throws -> String {
        let release = try await store.acquire()
        defer { release() }
        var state = try currentState()
        let index = try state.index(of: account)
        let registration = state.registrations[index]
        guard state.active == account.id, let current = registration.session else { throw CopilotOAuthError.signInRequired }
        guard current.permitted else { throw CopilotOAuthError.permission }
        let now = Date()
        if registration.pending == nil, current.expires > now,
           current.expires.timeIntervalSince(now) > 120 || (current.earliestRefresh ?? .distantPast) > now {
            try Task.checkCancellation()
            return current.access
        }

        let replacement: CopilotOAuthSession
        do {
            if let pending = registration.pending {
                replacement = pending
            } else {
                try Task.checkCancellation()
                // Complete a submitted rotation independently of cancellation of the
                // original request. A cancelled caller still cannot proceed to inference.
                let client = registration.client
                replacement = try await Task.detached { [transport] in
                    try await transport.refresh(current, client: client)
                }.value
            }
            if current.identity != replacement.identity {
                // In case discovery is offline after rotation, retain the new refresh
                // token. It is not available for inference until verification succeeds.
                if registration.pending == nil {
                    state.registrations[index].pending = replacement
                    try store.save(state)
                }
                let verified = try await transport.verify(replacement, client: registration.client, refresh: true)
                guard verified.subject == registration.subject else { throw CopilotOAuthError.identity }
            }
        } catch let error as CopilotOAuthError where error == .signInRequired || error == .identity {
            state.registrations[index].clear()
            state.revision = UUID()
            try store.save(state)
            throw error
        }
        state.registrations[index].session = replacement
        state.registrations[index].pending = nil
        try store.save(state)
        try Task.checkCancellation()
        guard replacement.permitted else { throw CopilotOAuthError.permission }
        guard replacement.expires > Date() else { throw CopilotOAuthError.signInRequired }
        return replacement.access
    }

    private func currentState() throws -> CopilotOAuthState {
        try Task.checkCancellation()
        guard let state = try store.read() else { throw CopilotOAuthError.signInRequired }
        return state
    }

    private func preparedState() async throws -> CopilotOAuthState {
        let release = try await store.acquire()
        defer { release() }
        try Task.checkCancellation()
        if let saved = try store.read() { return saved }
        let initial = CopilotOAuthState()
        try store.save(initial)
        return initial
    }
}
