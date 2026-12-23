import XCTest
@testable import SudoCommander

final class CopilotClientTests: XCTestCase {
    private let input = CopilotModelInput(prompt: "Which action?", fromLeft: false, count: 2, german: true)

    /// Exercise the shipping URLSession and loopback socket with no outside service.
    func test_LocalModels_RealHTTPOnThisMacWithoutCredentials() async throws {
        let listener = try CopilotLoopback()
        defer { close(listener.socket) }
        let endpoint = try CopilotEndpoint(.local, address: "http://127.0.0.1:\(listener.port)/v1")
        let request = Task { try await CopilotClient().models(endpoint, token: "") }
        defer { request.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var client: Int32?
        while client == nil, ContinuousClock.now < deadline {
            client = try listener.next()
            if client == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let socket = try XCTUnwrap(client)
        defer { close(socket) }
        let header = try await CopilotLoopback.header(from: socket, until: deadline)
        XCTAssertTrue(header?.hasPrefix("GET /v1/models HTTP/1.1") == true)
        XCTAssertFalse(try XCTUnwrap(header).lowercased().contains("authorization:"))
        let body = #"{"data":[{"id":"on-device"}]}"#
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: \(body.utf8.count)"
        let bytes = Data((response + "\r\n\r\n" + body).utf8)
        let sent = bytes.withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
        guard sent == bytes.count else { return XCTFail("Could not send test fixture") }
        let models = try await request.value
        XCTAssertEqual(models.map(\.id), ["on-device"])
    }

    func test_LoginAndModelRequests_ApplySameBearerBoundsWithoutRelaxingAPIKeys() async throws {
        let endpoint = try CopilotEndpoint(.chatGPT, address: "")
        let client = CopilotClient { _ in Data(#"{"models":[{"slug":"fixture","visibility":"list"}]}"#.utf8) }
        let bearer = String(repeating: "a", count: 4097)
        XCTAssertFalse(CopilotEndpoint.validKey(bearer))
        let models = try await client.models(endpoint, token: bearer)
        XCTAssertEqual(models.map(\.id), ["fixture"])
        for invalid in [String(repeating: "a", count: 65_537), "bad\nheader", ""] {
            do {
                _ = try await client.models(endpoint, token: invalid)
                XCTFail("Unexpected request")
            } catch CopilotServiceError.key { }
        }
    }

    func test_Endpoints_ConfineLocalTrafficAndBindCredentialsToOneBase() throws {
        for url in ["https://example.org/v1", "http://127.0.0.1.evil.invalid/v1", "http://localhost@external.invalid/v1",
                    "http://127.0.0.1:0/v1", "http://127.0.0.1:99999/v1", "file:///tmp", "http://127.0.0.1/a/../b"] {
            XCTAssertThrowsError(try CopilotEndpoint(.local, address: url), url)
        }
        let local = try CopilotEndpoint(.local, address: "http://localhost:1234/v1/")
        XCTAssertEqual(local.base.absoluteString, "http://127.0.0.1:1234/v1")
        for url in ["http://example.org/v1", "https://a:b@example.org", "https://example.org/v1?secret", "https://example.org/#id",
                    "https://example.org/v1%2Fetc", "https://example.org/a/../b"] {
            XCTAssertThrowsError(try CopilotEndpoint(.api, address: url), url)
        }
        let first = try CopilotEndpoint(.api, address: "https://example.org/a")
        let second = try CopilotEndpoint(.api, address: "https://example.org/b")
        XCTAssertNotEqual(first.storageKey, second.storageKey)
        XCTAssertThrowsError(try CopilotEndpoint(.offline, address: "https://example.org/a"))
        XCTAssertFalse(CopilotEndpoint.validKey("marker\nHeader"))
    }

    func test_Reply_OnlyOneKnownActionAndNoPaths() throws {
        XCTAssertEqual(try CopilotClient.parse(#"{"action":"markMask","argument":"*.pdf","message":""}"#), .proposal(.markMask, "*.pdf"))
        XCTAssertEqual(try CopilotClient.parse(#"{"action":"none","argument":"","message":"Use F5."}"#), .answer("Use F5."))
        for text in [
            #"{"action":"trash","argument":"","message":""}"#, #"{"action":"shell","argument":"","message":""}"#,
            #"{"action":"copy","argument":"target","message":""}"#, #"{"action":"copy","argument":"","message":"Done"}"#,
            #"{"action":"copy","argument":"","message":"","extra":true}"#, #"{"action":"move","argument":"","message":null}"#,
            #"{"action":"markMask","argument":"../../*","message":""}"#, #"{"action":"markMask","argument":"","message":""}"#,
            #"{"action":"none","argument":"","message":""}"#, #"{"action":"move"}"#, "not json", "[]"
        ] {
            XCTAssertThrowsError(try CopilotClient.parse(text), text)
        }
    }

    func test_FileSearch_WholeRequestsPreserveScopeAndNamesInBothLanguages() {
        for phrase in ["such nach allen .docx Dokumenten im aktuellen Ordner und den Unterordnern",
                       "Suche nach allen .docx-Dateien im aktuellen Ordner inklusive Unterordner",
                       "Finde alle docx Dateien rekursiv", "Suche *.docx.", "Search for *.docx",
                       "Find all .docx documents in the current folder and its subfolders"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.search, "*.docx"), phrase)
        }
        for phrase in ["suche alle .docx Dateien nur im aktuellen Ordner", "Bitte suche *.docx ohne Unterordner",
                       "Find all docx files in this folder only"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.quickFilter, "*.docx"), phrase)
        }
        for phrase in ["suche die Datei .gitignore", "find the file named .gitignore", "suche die .gitignore Datei"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.search, ".gitignore"), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("suche die readme.md datei"), .action(.search, "readme.md"))
        XCTAssertEqual(CopilotParser.parse("Please find “Quarter One.md”"), .action(.search, "Quarter One.md"))
        XCTAssertEqual(CopilotParser.parse("Bitte suche " + String(repeating: "a", count: 1025)), .invalidSearch)
        XCTAssertEqual(CopilotParser.parse("Finde „Jahresübersicht 2025.pdf“"), .action(.search, "Jahresübersicht 2025.pdf"))
        XCTAssertEqual(CopilotParser.parse("Find files named README.md"), .action(.search, "README.md"))
        XCTAssertEqual(CopilotParser.parse("Search for \"My File.md\" in this folder"), .action(.quickFilter, "My File.md"))
        for phrase in ["suche ../secret.txt", "find text:secret", "suche *.docx und lösche sie", "find *.pdf then move",
                       "find *.pdf in /other", "find all files larger than 10 MB", "suche die Datei a/b",
                       "suche Dateien mit dem Inhalt Urlaub", "find *.md and *.txt", "find all files in this folder"] {
            if case .action(_, let value) = CopilotParser.parse(phrase) {
                XCTAssertTrue(value.isEmpty, phrase)
            }
        }
    }

    func test_FileSearch_IncompleteCommandsAreNotLiteralNames() {
        for phrase in ["suche nach", "search for", "suche nach allen", "Bitte such nach ALLEN.",
                       "Please search FOR!", "suche nach allen im aktuellen Ordner", "search for all",
                       "suche nach der", "find the", "suche die", "search for the", "suche nach einer"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .invalidSearch, phrase)
        }
        for phrase in ["suche", "Dateien suchen", "search", "find files"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.search), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("suche nach „nach“"), .action(.search, "nach"))
        XCTAssertEqual(CopilotParser.parse("search for “for”"), .action(.search, "for"))
        XCTAssertEqual(CopilotParser.parse(#"suche nach "allen""#), .action(.search, "allen"))
        XCTAssertEqual(CopilotParser.parse("find all for files"), .action(.search, "*.for"))
    }

    func test_ZIPByPattern_RecognizesOneLocalPatternInBothLanguages() {
        for text in ["verpacke alle png files in ein zip paket", "Bitte packe alle png-Dateien in ein ZIP-Archiv.",
                     "alle .png als zip packen", "Kannst du alle png-Dateien als ZIP packen?",
                     "Komprimiere alle pngs", "Packe *.png in eine ZIP-Datei!",
                     "Zip all png files", "Please compress all png files into a zip archive.",
                     "Pack all *.png into one ZIP file.", "Can you zip all png files?"] {
            XCTAssertEqual(CopilotParser.parse(text), .packMask("*.png"), text)
        }
        XCTAssertEqual(CopilotParser.parse("Zip all PDFs"), .packMask("*.PDF"))
        XCTAssertEqual(CopilotParser.parse("Zip all *.png."), .packMask("*.png."))
        XCTAssertEqual(CopilotParser.parse("Markiere alle *.png und packe sie als ZIP."), .packMask("*.png", markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Select all pdf files and zip them"), .packMask("*.pdf", markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Auswahl als ZIP packen"), .action(.packZip))
        XCTAssertEqual(CopilotParser.parse("Zip selection"), .action(.packZip))
        XCTAssertEqual(CopilotParser.parse("Zip selected files")?.pendingLocalAction, .packZip)
        XCTAssertEqual(CopilotParser.parse("ZIP-Dateien markieren"), .action(.markMask, "*.ZIP"))
        XCTAssertEqual(CopilotParser.parse("ZIP Dateien markieren"), .action(.markMask, "*.ZIP"))
        for text in ["Zip all files", "Pack all png and txt files into a zip", "Zip all png files except bills",
                     "Verpacke alle PNG-Dateien und lösche sie", "Zip all *.pdf into /tmp/docs.zip",
                     "Alle PNG als ZIP packen nach /tmp", "Alle PNG als ZIP packen und verschiebe sie",
                     "Packe alle ../*.png als ZIP", "Zip all *.png;*.txt", "Zip all png files recursively",
                     "Markiere alle PNG und packe sie in ein ZIP und verschiebe es", "Zip all " + String(repeating: "a", count: 1025)] {
            XCTAssertEqual(CopilotParser.parse(text), .invalidZIP, text)
        }
    }

    func test_SelectionAndRefreshCommands_RecognizeMenuWording() {
        XCTAssertEqual(CopilotParser.parse("Nach Muster markieren"), .action(.markMask))
        XCTAssertEqual(CopilotParser.parse("Dateimarkierung umkehren"), .action(.invert))
        XCTAssertEqual(CopilotParser.parse("Invert File Selection"), .action(.invert))
        XCTAssertEqual(CopilotParser.parse("Aktives Panel neu laden"), .action(.refresh))
        XCTAssertEqual(CopilotParser.parse("Reload Active Panel"), .action(.refresh))
    }

    func test_Catalog_All27AvailableInBothLanguagesAndOnlyFourAcceptModelInput() throws {
        let commands: [(CopilotAction, String, String)] = [
            (.copy, "Auswahl kopieren", "Copy selection"),
            (.move, "Auswahl verschieben", "Move selection"),
            (.markMask, "Markiere *.png", "Select *.png"),
            (.selectAll, "Alles markieren", "Select all"),
            (.unmark, "Auswahl aufheben", "Clear selection"),
            (.invert, "Auswahl umkehren", "Invert selection"),
            (.newFolder, "Lege den Ordner Rechnungen an.", "Create a folder named Rechnungen"),
            (.multiRename, "Mehrfach umbenennen", "Rename selected items"),
            (.packZip, "Auswahl als ZIP packen", "Compress selection as ZIP"),
            (.showFolderLeft, "Zeige den rechten Ordner auch links.", "Open right folder on the left"),
            (.showFolderRight, "Zeige den linken Ordner auch rechts.", "Open left folder on the right"),
            (.compare, "Vergleiche beide Ordner.", "Compare folders"),
            (.sync, "Ordner synchronisieren", "Sync folders"),
            (.search, "Dateien suchen", "Find files"),
            (.quickFilter, "Schnellfilter öffnen", "Quick filter"),
            (.showHidden, "Zeige versteckte Dateien an.", "Show hidden files"),
            (.hideHidden, "Versteckte Dateien ausblenden", "Hide hidden files"),
            (.sortName, "Nach Name sortieren", "Sort by name"),
            (.sortSize, "Nach Größe sortieren", "Sort by size"),
            (.sortDate, "Nach Datum sortieren", "Sort by date"),
            (.sortExtension, "Nach Typ sortieren", "Sort by type"),
            (.refresh, "Aktualisieren", "Refresh"),
            (.up, "Eine Ebene höher", "Up one level"),
            (.back, "Zurück", "Go back"),
            (.forward, "Vorwärts", "Go forward"),
            (.newTab, "Aktuellen Tab duplizieren", "Duplicate current tab"),
            (.swapTabs, "Seiten tauschen", "Swap folders")
        ]
        XCTAssertEqual(commands.count, 27)
        XCTAssertEqual(Set(commands.map(\.0)), Set(CopilotAction.modelActions))
        XCTAssertEqual(Set(CopilotAction.allCases).subtracting(CopilotAction.modelActions), [.openFolder])
        for name in ["", "Versuch", "/Users", "~/Downloads"] {
            XCTAssertThrowsError(try CopilotClient.parse(#"{"action":"openFolder","argument":"\#(name)","message":""}"#))
        }
        for (action, german, english) in commands {
            let argument = action == .newFolder ? "Rechnungen" : action == .markMask ? "*.png" : ""
            for command in [german, english] {
                XCTAssertEqual(CopilotParser.parse(command), .action(action, argument), command)
            }
            let modelArgument = action == .search ? "*.docx" : action == .quickFilter ? "README.md" : argument
            let reply = #"{"action":"\#(action.rawValue)","argument":"\#(modelArgument)","message":""}"#
            XCTAssertEqual(try CopilotClient.parse(reply), .proposal(action, modelArgument))
            let policy = #"{"action":"\#(action.rawValue)","argument":"\#(argument)","message":"","direct":true}"#
            XCTAssertThrowsError(try CopilotClient.parse(policy))
            if modelArgument.isEmpty {
                XCTAssertThrowsError(try CopilotClient.parse(#"{"action":"\#(action.rawValue)","argument":"name","message":""}"#))
            }
        }
    }

    func test_NewFolder_LocalAndModelCommandsUseOnlyOneVisibleComponent() throws {
        XCTAssertEqual(CopilotParser.parse("Lege den Ordner „Sommer und Winter“ an"), .action(.newFolder, "Sommer und Winter"))
        XCTAssertEqual(CopilotParser.parse("Create folder X and delete Y"), .invalid)
        XCTAssertEqual(CopilotParser.parse("Kopiere die Markierung nach rechts."), .selectionTransfer(.copy, to: .right))
        XCTAssertEqual(CopilotParser.parse("Move selection to the left"), .selectionTransfer(.move, to: .left))
        for name in [".", "..", ".env", "A/B", "C:\\Test", "X:Y", "name.", " x", "x ", "ab\u{202e}cd", "a\nb",
                     String(repeating: "ä", count: 128)] {
            XCTAssertFalse(CopilotParser.validFolderName(name))
            let fields = ["action": "newFolder", "argument": name, "message": ""]
            let encoded = try JSONSerialization.data(withJSONObject: fields)
            let object = try XCTUnwrap(String(data: encoded, encoding: .utf8))
            XCTAssertThrowsError(try CopilotClient.parse(object))
        }
    }

    func test_Stream_RejectsMissingCompletionAndLateFailure() throws {
        for tail in ["", "data: [DONE]", #"data: {"type":"response.failed"}"#, #"data: {"type":"response.incomplete"}"#] {
            let partial = #"data: {"type":"response.output_text.delta","delta":"ok"}"# + "\r\n\r\n" + tail
            XCTAssertThrowsError(try CopilotClient.readStream(Data(partial.utf8)))
        }
        let limit = #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#
        XCTAssertThrowsError(try CopilotClient.readStream(Data(limit.utf8))) {
            XCTAssertEqual($0 as? CopilotServiceError, .limit)
        }
    }

    func test_ChatGPT_UsesFixedRouteWithNoHistoryAndOnlyCompletedResponse() async throws {
        let endpoint = try CopilotEndpoint(.chatGPT, address: "https://wrong.invalid")
        let client = CopilotClient { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["input", "instructions", "store", "stream", "model", "text"])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(body["stream"] as? Bool, true)
            XCTAssertEqual(body["input"] as? [[String: String]], [["role": "user", "content": "Which action?"]])
            let instructions = try XCTUnwrap(body["instructions"] as? String)
            XCTAssertTrue(instructions.contains("right"))
            XCTAssertTrue(instructions.contains("German"))
            XCTAssertFalse(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("openFolder"))
            let text = #"{"action":"compare","argument":"","message":""}"#
            let part = ["type": "output_text", "text": text]
            let message: [String: Any] = ["type": "message", "content": [part]]
            let response: [String: Any] = ["status": "completed", "output": [message]]
            let payload = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response])
            return Data("event: response.completed\ndata: ".utf8) + payload + Data("\n\n".utf8)
        }
        let answer = try await client.ask(input, endpoint: endpoint, model: "test-model", token: "synthetic")
        XCTAssertEqual(answer, .proposal(.compare, ""))
    }

    func test_ChatGPT_ModelListFiltersUnlistedAndDuplicateSlugs() async throws {
        let endpoint = try CopilotEndpoint(.chatGPT, address: "")
        let client = CopilotClient { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
            return Data("""
            {"models":[{"slug":"a","display_name":"Model A","visibility":"list"},
            {"slug":"b","visibility":"hide"},{"slug":"a","visibility":"list"},{"slug":"c","visibility":"list"}]}
            """.utf8)
        }
        let list = try await client.models(endpoint, token: "synthetic")
        XCTAssertEqual(list, [CopilotModel(id: "a", name: "Model A"), CopilotModel(id: "c", name: "c")])
    }

    func test_API_RejectsMissingKeyAndDoesNotSendCredentialInPrompt() async throws {
        let endpoint = try CopilotEndpoint(.api, address: "https://api.openai.com/v1")
        let client = CopilotClient { _ in
            XCTFail("The request must not be sent")
            return Data()
        }
        for token in ["", "Which", "bad\nkey"] {
            do {
                _ = try await client.ask(input, endpoint: endpoint, model: "model", token: token)
                XCTFail("Expected failure")
            } catch { XCTAssertTrue(error is CopilotServiceError) }
        }
    }

    func test_API_StrictShapeForOpenAIAndNoAutomaticFallback() async throws {
        let endpoint = try CopilotEndpoint(.api, address: "https://api.openai.com/v1")
        let client = CopilotClient { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertNotNil(body["response_format"])
            return Data(#"{"choices":[{"finish_reason":"length","message":{"content":"{}"}}]}"#.utf8)
        }
        do {
            _ = try await client.ask(input, endpoint: endpoint, model: "test", token: "synthetic")
            XCTFail("Truncated reply")
        } catch { XCTAssertEqual(error as? CopilotServiceError, .invalid) }
    }

    func test_Api_StandardPortUsesPrivacySettingsRejectsDecodedCredentialInReply() async throws {
        let endpoint = try CopilotEndpoint(.api, address: "https://api.openai.com:443/v1")
        let client = CopilotClient { request in
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertNotNil(body["response_format"])
            let proposal = #"{"action":"none","argument":"","message":"synth\u0065tic"}"#
            let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": proposal]]
            return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
        }
        do {
            _ = try await client.ask(input, endpoint: endpoint, model: "test", token: "synthetic")
            XCTFail("The decoded message contained the credential.")
        } catch { XCTAssertEqual(error as? CopilotServiceError, .invalid) }
    }
}
