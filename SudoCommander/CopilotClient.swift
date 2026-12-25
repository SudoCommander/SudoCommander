import Foundation
import CryptoKit

/// Secrets are retrieved only for the selected service, off the main actor.
actor CopilotKeys {
    private let temporary: Bool
    private var values: [String: String] = [:]
    private var revisions: [String: String] = [:]

    struct Credential: Sendable {
        let value: String
        let revision: String
        var fingerprint: Data { Data(SHA256.hash(data: Data(value.utf8))) }
        static let empty = Credential(value: "", revision: "")
    }

    init(inMemory: Bool = false) { temporary = inMemory }

    func credential(_ endpoint: CopilotEndpoint) throws -> Credential {
        if temporary {
            return Credential(value: values[endpoint.storageKey] ?? "", revision: revisions[endpoint.storageKey] ?? "")
        }
        guard let entry = try CopilotKeychain.credential(endpoint.storageKey) else { return .empty }
        guard let secret = String(data: entry.data, encoding: .utf8), CopilotEndpoint.validKey(secret) else {
            throw CopilotServiceError.key
        }
        return Credential(value: secret, revision: entry.revision)
    }

    func write(_ key: String?, to endpoint: CopilotEndpoint) throws {
        if temporary {
            values[endpoint.storageKey] = key
            revisions[endpoint.storageKey] = key == nil ? nil : UUID().uuidString
        } else if let key {
            try CopilotKeychain.save(Data(key.utf8), for: endpoint.storageKey)
        } else {
            try CopilotKeychain.delete(endpoint.storageKey)
        }
    }
}

enum CopilotProvider: String, CaseIterable {
    case offline, chatGPT, api, local

    var title: String {
        switch self {
        case .offline: return String(localized: "Offline")
        case .chatGPT: return "ChatGPT"
        case .api: return String(localized: "API key")
        case .local: return String(localized: "Local model")
        }
    }

    var defaultEndpoint: String {
        switch self {
        case .offline: return ""
        case .api, .chatGPT: return "https://api.openai.com/v1"
        case .local: return "http://127.0.0.1:1234/v1"
        }
    }
}

enum CopilotServiceError: LocalizedError {
    case endpoint, key, keyChanged, model, input, rejected, invalid, searchOnly, limit, connection, permission, unavailable

    var errorDescription: String? {
        switch self {
        case .endpoint: return String(localized: "Enter an HTTPS API or local loopback URL without credentials or a query.")
        case .key: return String(localized: "Save a valid API key for this exact address.")
        case .keyChanged: return String(localized: "The stored key changed. Review and save the connection again.")
        case .model: return String(localized: "Choose an available model or enter a valid model ID for your API.")
        case .input: return String(localized: "Use a prompt of up to 4,000 characters without access credentials.")
        case .rejected: return String(localized: "Request rejected. Check model support for structured replies.")
        case .invalid: return String(localized: "The reply was incomplete or invalid. No action was prepared.")
        case .searchOnly: return String(localized: "I can suggest a search here. Which file name or file type should I look for?")
        case .limit: return String(localized: "Usage limit reached. Check the usage settings for this provider.")
        case .connection: return String(localized: "Could not reach the model service. Check the address and connection.")
        case .permission: return String(localized: "Access denied. Check the account, permissions or API key.")
        case .unavailable: return String(localized: "This service is temporarily unavailable. Try again later.")
        }
    }
}

/// A credential is scoped to the exact provider, host, port and base path selected by the user.
struct CopilotEndpoint: Equatable {
    let provider: CopilotProvider
    let base: URL

    init(_ provider: CopilotProvider, address: String) throws {
        let raw = provider == .chatGPT ? provider.defaultEndpoint : address
        guard provider != .offline, raw.count <= 512,
              raw.range(of: #"^[a-zA-Z0-9._:/\[\]~-]+$"#, options: .regularExpression) != nil,
              var parts = URLComponents(string: raw), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !parts.path.contains("//"), (1...65535).contains(parts.port ?? 443) else { throw CopilotServiceError.endpoint }

        let scheme = parts.scheme?.lowercased()
        if provider == .local {
            guard ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
                  scheme == "http" || scheme == "https" else { throw CopilotServiceError.endpoint }
            if host == "localhost" { parts.host = "127.0.0.1" }
        } else {
            guard scheme == "https" else { throw CopilotServiceError.endpoint }
        }
        if parts.path.last == "/" { parts.path.removeLast() }
        guard let url = parts.url, url.host != nil else { throw CopilotServiceError.endpoint }
        self.provider = provider
        self.base = url
    }

    var storageKey: String {
        let bytes = Data((provider.rawValue + "|" + base.absoluteString).utf8)
        return "copilot.api." + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct CopilotModel: Equatable {
    let id: String
    let name: String
}

struct CopilotModelInput {
    let prompt: String
    let fromLeft: Bool?
    let count: Int?
    let german: Bool

    var history: [CopilotTurn] = []

    var adviceOnly: Bool { fromLeft == nil || count == nil }
}

enum CopilotReply: Equatable {
    case answer(String, suggestions: [CopilotSuggestion] = [])
    case proposal(CopilotAction, String)
    case file(CopilotFileIntent)
    case requestInventory(String)

    var requiresPanels: Bool {
        if case .answer(_, let offers) = self { return offers.contains(where: \.requiresPanels) }
        return true
    }
}

/// Only explicit model inputs cross this boundary. There is no access to the panels or the local log.
struct CopilotClient {
    typealias Fetch = @Sendable (URLRequest) async throws -> Data
    private let fetch: Fetch

    init(fetch: @escaping Fetch = { try await CopilotHTTP.fetch($0) }) {
        self.fetch = fetch
    }

    static func validModel(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 160 && !name.hasPrefix("sk-")
            && name.range(of: #"^[A-Za-z0-9._:/@+-]+$"#, options: .regularExpression) != nil
            && name.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func request(_ endpoint: CopilotEndpoint, _ path: String, _ token: String) throws -> URLRequest {
        let valid = endpoint.provider == .chatGPT ? CopilotOAuthTransport.visible(token) : CopilotEndpoint.validKey(token)
        guard valid || (token.isEmpty && endpoint.provider == .local) else { throw CopilotServiceError.key }
        var request = URLRequest(url: endpoint.base.appendingPathComponent(path))
        request.timeoutInterval = 90
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    func models(_ endpoint: CopilotEndpoint, token: String) async throws -> [CopilotModel] {
        let data = try await fetch(request(endpoint, "models", token))
        let chat = endpoint.provider == .chatGPT
        let object = try Self.object(data)
        guard let values = object[chat ? "models" : "data"] as? [[String: Any]] else { throw CopilotServiceError.invalid }
        var seen = Set<String>()
        let ids = values.compactMap { row -> CopilotModel? in
            guard !chat || row["visibility"] as? String == "list",
                  let id = row[chat ? "slug" : "id"] as? String, Self.validModel(id),
                  token.isEmpty || !id.contains(token), seen.insert(id).inserted else { return nil }
            let name = row["display_name"] as? String ?? id
            let showName = chat && name.count <= 100 && !name.isEmpty && !name.contains(token)
                && name.rangeOfCharacter(from: .controlCharacters) == nil
            return CopilotModel(id: id, name: showName ? name : id)
        }
        guard !ids.isEmpty else { throw CopilotServiceError.model }
        return Array(ids.prefix(500))
    }

    func ask(_ input: CopilotModelInput, endpoint: CopilotEndpoint, model: String, token: String) async throws -> CopilotReply {
        guard input.history.count <= 3, !input.adviceOnly || input.history.isEmpty,
              input.history.allSatisfy({ $0.fits && (token.isEmpty || (!$0.question.contains(token) && !$0.answer.contains(token))) })
        else { throw CopilotServiceError.input }
        let body = try Self.body(input, endpoint: endpoint, model: model)
        let text = try await requestReply(body, prompt: input.prompt, endpoint: endpoint, model: model, token: token)
        let reply = try Self.parse(text, question: input.prompt)
        guard !input.adviceOnly || !reply.requiresPanels else { throw CopilotServiceError.searchOnly }
        switch reply {
        case .answer(let message, let offers):
            guard token.isEmpty || (!message.contains(token) && !offers.contains { $0.command.contains(token) }) else {
                throw CopilotServiceError.invalid
            }
        case .file:
            // All literal arguments originate in the credential-checked question.
            break
        case .proposal(_, let value), .requestInventory(let value):
            guard token.isEmpty || !value.contains(token) else { throw CopilotServiceError.invalid }
        }
        return reply
    }

    func requestReply(_ body: Data, prompt: String, endpoint: CopilotEndpoint, model: String, token: String) async throws -> String {
        guard Self.validModel(model), token.isEmpty || !model.contains(token) else { throw CopilotServiceError.model }
        guard !prompt.isEmpty, prompt.count <= 4000, prompt.utf8.count <= 16_000,
              token.isEmpty || !prompt.contains(token) else { throw CopilotServiceError.input }
        let chat = endpoint.provider == .chatGPT
        var operation = try request(endpoint, chat ? "responses" : "chat/completions", token)
        operation.httpMethod = "POST"
        operation.setValue("application/json", forHTTPHeaderField: "Content-Type")
        operation.setValue(chat ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        operation.httpBody = body
        try Task.checkCancellation()
        let data = try await fetch(operation)
        try Task.checkCancellation()
        return try chat ? Self.readStream(data) : Self.readChat(data)
    }

    private static func instructions(_ input: CopilotModelInput, actions: [String]) -> String {
        let searches = """
        For searches, use action "suggest" with a complete search command in argument.
        Ask a short question in message describing the exact search scope and any conditions the search cannot apply.
        The user can run it with one click. Never give instructions to type or run the command manually.
        If a required detail is missing, use "none" and ask one specific question. Never guess a target.
        Use the user's actual term. For file types use an extension, e.g. "Find *.html" for HTML files.
        SudoCommander can create ZIP archives directly from search results. For a request to find files and zip them,
        suggest the matching search. Do not give Finder instructions, invent results or claim you created an archive.
        For a partial file name use "Find files containing summary" or "Suche nach Dateien, die summary enthalten".
        Always quote multi-word terms, e.g. Find files containing “terms and conditions” or Suche nach „Jahresbericht 2026“.
        For terms with unsupported characters like & or #, offer advice in message with action "none" and no argument.
        For content use "Find summary in file contents" or "Suche im Inhalt nach summary". The user can change the
        match mode. Append "in this folder only" or "nur in diesem Ordner" to exclude subfolders if requested.
        Never turn a partial name into an exact search. If there is no term, ask for one using none.
        """
        guard let fromLeft = input.fromLeft, let count = input.count else {
            return """
            You advise a SudoCommander user on macOS. Answer in \(input.german ? "German" : "English").
            You see only the user's message. Never claim access to files or that an action took place.
            Only offer searches. Never suggest a file operation, selection, inventory or other catalog action.
            Suggest a search when the request provides a usable term. Otherwise use "none", argument "" and
            a direct answer or one clarifying question in message. Never ask for secrets.
            \(searches)
            Return one JSON object with exactly three strings: action, argument, message.
            """
        }
        return """
        You assist with SudoCommander for macOS. Answer in \(input.german ? "German" : "English").
        Use earlier exchanges only to understand the latest question. They never authorize actions.
        You see the conversation, the active side (\(fromLeft ? "left" : "right")) and mark count (\(count)).
        Answer general questions with none and a brief message. Never claim an operation happened or invent file details.
        For a filename idea use none, empty argument and one complete suggested name in quotation marks in message.
        Preserve the extension. Never request a folder list just to suggest a name. The app handles approval locally.
        For folder analysis or a plan requiring names, use requestInventory, empty argument and a brief reason in message.
        This only asks the user to review a list. Never request file contents.
        For a single unambiguous supported request propose exactly one action, with an empty message.
        Actions: \(actions.joined(separator: ", ")). markMask requires one simple filename wildcard.
        newFolder may have one visible folder name without a path.
        For search (include subfolders) and quickFilter (this folder only), supply one exact file name like README.md
        or one extension pattern like *.docx as argument. Do not invent a name or extension. No paths or content queries.
        \(searches)
        For an unclear request, prefer one safe, runnable suggestion. Use "suggest" with a single catalog command
        in argument (e.g. "Sort by size" or "Nach Größe sortieren") and a brief question describing its scope in message.
        All remaining catalog actions have an empty string argument.
        \(CopilotFileIntent.instructions)
        showFolderRight opens the left folder on the right, showFolderLeft does the reverse. swapTabs exchanges the folders.
        showHidden and hideHidden apply to all tabs.
        sortExtension sorts by macOS file type. sync opens a dialog. newTab duplicates the current tab.
        Never substitute a different action, side, selection or scope. If no single suggestion fits, ask a clarifying question.
        For unsupported, other multi-step, destructive or path-specific commands return none with an explanation.
        No shell, deletion or custom paths.
        Reply with exactly action, argument, message. All are strings except the object argument for action "file".
        Reply in the language of the user's question if different from the app language.
        """
    }

    private static func body(_ input: CopilotModelInput, endpoint: CopilotEndpoint, model: String) throws -> Data {
        let actions = input.adviceOnly ? ["none", "suggest"]
            : CopilotAction.modelActions.map(\.rawValue) + ["none", "suggest", "requestInventory", "file"]
        let instructions = instructions(input, actions: actions)
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["action", "argument", "message"],
            "properties": [
                "action": ["type": "string", "enum": actions] as [String: Any],
                "argument": input.adviceOnly ? ["type": "string"] : CopilotFileIntent.argumentSchema,
                "message": ["type": "string"]
            ]
        ]
        return try encode(prompt: input.prompt, instructions: instructions, name: "file_action", schema: schema,
                          endpoint: endpoint, model: model, history: input.history)
    }

    static func encode(prompt: String, instructions: String, name: String, schema: [String: Any],
                       endpoint: CopilotEndpoint, model: String, requireSchema: Bool = false,
                       history: [CopilotTurn] = []) throws -> Data {
        let dialogue = history.flatMap {
            [["role": "user", "content": $0.question], ["role": "assistant", "content": $0.answer]]
        } + [["role": "user", "content": prompt]]
        let spec: [String: Any] = ["name": name, "schema": schema, "strict": true]
        var body: [String: Any] = ["model": model]
        if endpoint.provider == .chatGPT {
            body["instructions"] = instructions
            body["input"] = dialogue
            body["store"] = false
            body["stream"] = true
            body["text"] = ["format": spec.merging(["type": "json_schema"]) { _, new in new }]
        } else {
            body["messages"] = [["role": "system", "content": instructions]] + dialogue
            let standardAPI = endpoint.base.host?.lowercased() == "api.openai.com" && (endpoint.base.port ?? 443) == 443
                && endpoint.base.path == "/v1"
            if requireSchema || standardAPI {
                body["response_format"] = ["type": "json_schema", "json_schema": spec] as [String: Any]
                body["store"] = false
            }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func parse(_ text: String, question: String = "") throws -> CopilotReply {
        guard text.utf8.count <= 8192 else { throw CopilotServiceError.invalid }
        let fields = try object(Data(text.utf8))
        guard fields.count == 3, let name = fields["action"] as? String,
              let message = fields["message"] as? String else { throw CopilotServiceError.invalid }
        if name == "file", message.isEmpty, let fields = fields["argument"] as? [String: String] {
            return .file(try CopilotFileIntent(proposal: fields, question: question))
        }
        guard let argument = fields["argument"] as? String else { throw CopilotServiceError.invalid }
        let hasMessage = !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch name {
        case "none" where hasMessage && argument.isEmpty:
            return .answer(message, suggestions: CopilotSuggestion.quotedSearches(in: message, question: question))
        case "suggest":
            if let offer = CopilotSuggestion(argument) {
                return .answer(hasMessage ? message : offer.label, suggestions: [offer])
            }
            // A malformed command cannot make its accompanying prose actionable.
            guard hasMessage else { throw CopilotServiceError.invalid }
            return .answer(message)
        case "requestInventory" where hasMessage && argument.isEmpty: return .requestInventory(message)
        default: break
        }
        guard message.isEmpty, let action = CopilotAction(rawValue: name) else { throw CopilotServiceError.invalid }
        if action.isFilenameSearch, argument.isEmpty {
            return .answer(String(localized: "Enter a file name or extension, for example “Find README.md” or “Find *.docx”."))
        }
        guard validProposal(action, argument: argument) else { throw CopilotServiceError.invalid }
        return .proposal(action, argument)
    }

    static func validProposal(_ action: CopilotAction, argument: String) -> Bool {
        guard CopilotAction.modelActions.contains(action) else { return false }
        switch action {
        case .search, .quickFilter: return CopilotFilenameSearch(argument) != nil
        case .markMask: return CopilotParser.validMask(argument)
        case .newFolder: return argument.isEmpty || CopilotParser.validFolderName(argument)
        default: return argument.isEmpty
        }
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CopilotServiceError.invalid }
        return object
    }

    private static func readChat(_ data: Data) throws -> String {
        let object = try self.object(data)
        guard let choices = object["choices"] as? [[String: Any]], choices.count == 1, let choice = choices.first,
              choice["finish_reason"] as? String == "stop", let answer = choice["message"] as? [String: Any],
              answer["tool_calls"] == nil, let text = answer["content"] as? String else { throw CopilotServiceError.invalid }
        return text
    }

    /// Wait for a terminal event even when text deltas look complete.
    static func readStream(_ data: Data) throws -> String {
        guard let body = String(data: data, encoding: .utf8) else { throw CopilotServiceError.invalid }
        var result: String?
        for line in body.split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            let raw = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if raw == "[DONE]" { break }
            let event = try object(Data(raw.utf8))
            guard let type = event["type"] as? String else { throw CopilotServiceError.invalid }
            if ["response.failed", "response.incomplete", "error"].contains(type) {
                let response = event["response"] as? [String: Any]
                let error = (response?["error"] ?? event["error"]) as? [String: Any]
                throw failure(status: nil, code: (error?["code"] ?? event["code"]) as? String)
            }
            guard type == "response.completed" else { continue }
            guard result == nil, let response = event["response"] as? [String: Any], response["status"] as? String == "completed",
                  let items = response["output"] as? [[String: Any]],
                  items.allSatisfy({ ["reasoning", "message"].contains($0["type"] as? String ?? "") }) else {
                throw CopilotServiceError.invalid
            }
            let messages = items.filter { $0["type"] as? String == "message" }
            guard messages.count == 1, let parts = messages[0]["content"] as? [[String: Any]], parts.count == 1,
                  parts[0]["type"] as? String == "output_text", let text = parts[0]["text"] as? String else {
                throw CopilotServiceError.invalid
            }
            result = text
        }
        guard let result else { throw CopilotServiceError.invalid }
        return result
    }

    static func failure(status: Int?, code: String?) -> CopilotServiceError {
        if status == 429 || code == "subscription_sharing_usage_limit_exceeded" { return .limit }
        if status == 401 || status == 403 || code == "subscription_sharing_user_not_eligible" { return .permission }
        if status == 503 || code == "subscription_sharing_usage_unavailable" { return .unavailable }
        return .rejected
    }
}

private final class CopilotHTTP: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func fetch(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: CopilotHTTP(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw CopilotServiceError.invalid }
        let limit = 2 * 1024 * 1024
        guard http.expectedContentLength <= limit else { throw CopilotServiceError.invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw CopilotServiceError.invalid }
            data.append(byte)
        }
        if http.statusCode != 200 {
            let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let error = body?["error"] as? [String: Any]
            throw CopilotClient.failure(status: http.statusCode, code: error?["code"] as? String)
        }
        return data
    }
}
