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

    func test_SearchSuggestions_KeepTheLiteralAndScopeInBothLanguages() {
        for phrase in ["suche nach summary", "find summary", "suche unscharf nach allen Files die summary enthalten",
                       "Finde alle Dateien, die summary enthalten.", "Suche nach summary im Dateinamen",
                       "Bitte suche unscharf nach summary", "Search for files containing summary",
                       "Find all files that contain summary", "Find files with summary in the name",
                       "Find all files containing summary in their names", "Suche Dateien, die im Namen summary enthalten",
                       "Fuzzy search for summary", "Find *summary*", "Could you find summary?"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "summary", .partialName), phrase)
        }
        for phrase in ["Suche im Dateiinhalt nach summary", "Finde alle Dateien, die summary im Inhalt enthalten",
                       "Suche Dateien, die im Inhalt summary enthalten", "Search file contents for summary",
                       "Find summary in file contents", "Search for files whose contents contain summary"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "summary", .content), phrase)
        }
        for phrase in ["Suche nach Dateien, die „Quarter One“ enthalten, ohne Unterordner",
                       "Find all files containing “Quarter One” in this folder only"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.quickFilter, "Quarter One", .partialName), phrase)
        }
        for phrase in ["Find the file named summary", "Suche die Datei summary", "Find “summary”"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.search, "summary"), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("Find summary.pdf"), .action(.search, "summary.pdf"))
        for phrase in ["Suche unscharf nach „Quarter One“", "Fuzzy search for \"Quarter One\""] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "Quarter One", .partialName))
        }
    }

    func test_FlexibleSearch_QuotedAndPlainPhrasesAreSuggestionsUnlessExplicitlyExact() {
        for phrase in ["suche nach Meeting Summary", "suche nach „Meeting Summary“", "Find “Meeting Summary”",
                       "Find files containing Meeting Summary", "Find files with Meeting Summary",
                       "Suche Dateien mit Meeting Summary", "Suche nach Meeting Summary?",
                       "Find all files that contain Meeting Summary?", "Fuzzy search for Meeting Summary"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "Meeting Summary", .partialName), phrase)
        }
        for phrase in ["suche Dateien mit summary", "find files with summary", "suche nach summary?",
                       "suche unscharf nach allen Files die summary enthalten?", "suche in allen Dateien nach summary"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "summary", .partialName), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("Find files with Meeting Summary in this folder only?"),
                       .searchSuggestion(.quickFilter, "Meeting Summary", .partialName))
        XCTAssertEqual(CopilotParser.parse("Suche im Inhalt nach Meeting Summary?"),
                       .searchSuggestion(.search, "Meeting Summary", .content))
        XCTAssertEqual(CopilotParser.parse("Find file “Meeting Summary”"), .action(.search, "Meeting Summary"))
        XCTAssertEqual(CopilotParser.parse("Find “Meeting Summary.md”"), .action(.search, "Meeting Summary.md"))
        XCTAssertEqual(CopilotParser.parse("Find Meeting Summary 2026"), .searchSuggestion(.search, "Meeting Summary 2026", .partialName))
        for phrase in ["find files with", "find files containing one then move", "search for foo and delete",
                       "suche nach foo und lösche sie", "find *.pdf?", "find a?b", "suche Dateien mit ../secret",
                       "find files with text:secret", "suche nach den schönen Dateien von letzter Woche",
                       "find files with one or two", "find all files larger than 10 MB", "could you find ../secret?",
                       "could you find out ../secret?", "find files with foo delete them", "suche nach foo lösche sie"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .invalidSearch, phrase)
        }
    }

    func test_SearchSuggestions_RejectUnsafeAndIncompleteTermsLocally() {
        for phrase in ["Find files containing text:secret", "suche Dateien, die ../test enthalten",
                       "Find files containing hello and copy them", "suche unscharf nach foo und lösche sie",
                       "Find files containing *.pdf", "Find files containing foo\u{202E}bar",
                       "Find files containing", "Suche unscharf nach", "Find files containing " + String(repeating: "x", count: 256)] {
            XCTAssertEqual(CopilotParser.parse(phrase), .invalidSearch, phrase)
        }
    }

    func test_FlexibleSearch_PreservesPolitePatternsWithoutTreatingFiltersAsNames() {
        XCTAssertEqual(CopilotParser.parse("Can you find *.pdf?"), .action(.search, "*.pdf"))
        XCTAssertEqual(CopilotParser.parse("Could you find *summary*?"), .searchSuggestion(.search, "summary", .partialName))
        for phrase in ["Find *.pdf?", "Can you find *.pdf??", "Could you find a?b?", "Find notes from last week",
                       "Find photos larger than 10 MB", "Suche Fotos größer als 5 MB", "Suche Notizen vom letzten Monat"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .invalidSearch, phrase)
        }
    }

    func test_IndirectQuestionsArticlesAndExtensionsDoNotBecomeLiteralPhrases() {
        XCTAssertNil(CopilotParser.parse("Find out how sync works"))
        XCTAssertNil(CopilotParser.parse("Find out which folder is largest?"))
        XCTAssertEqual(CopilotParser.parse("Find out ../secret"), .invalidSearch)
        for phrase in ["find the summary", "suche die summary", "suche nach der summary", "Suche Dateien mit dem Namen summary",
                       "find files with name summary", "Find files with the name summary", "Finde Dateien mit Namen summary"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .searchSuggestion(.search, "summary", .partialName), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("Finde heraus ../secret"), .invalidSearch)
        XCTAssertEqual(CopilotParser.parse("Suche Dateien mit dem Namen Meeting Summary"),
                       .searchSuggestion(.search, "Meeting Summary", .partialName))
        for phrase in ["suche Dateien mit Endung pdf", "find files with extension pdf", "Find files with the extension .pdf"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.search, "*.pdf"), phrase)
        }
        XCTAssertEqual(CopilotParser.parse("find files with extension pdf and delete"), .invalidSearch)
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

    func test_SearchZIP_OneLocalNameOrExtensionInBothLanguages() throws {
        for text in ["suche nach Kanban und erstelle eine ZIP Datei", "Suche Kanban und erstelle daraus ein ZIP-Archiv.",
                     "Bitte suche nach Kanban und packe sie in eine ZIP-Datei!", "Find Kanban and create a ZIP file",
                     "Find files containing Kanban and zip them", "Can you search for Kanban and then make a zip?",
                     "Suche nach „Kanban“ und erstelle eine ZIP-Datei", "Find “Kanban” and zip those files",
                     "Suche nach Kanban und zip sie", "Find Kanban and zip them"] {
            let request = try XCTUnwrap(CopilotParser.parse(text), text)
            guard case .packSearch(let search) = request else { return XCTFail(text) }
            XCTAssertEqual(search.term, "Kanban", text)
            XCTAssertFalse(search.exact, text)
            XCTAssertEqual(request.pendingLocalAction, .packZip)
            XCTAssertFalse(request.canRefreshSearch)
            XCTAssertNil(CopilotSuggestion(text))
        }
        XCTAssertEqual(CopilotParser.parse("Find *.html and zip them."), .packMask("*.html"))
        XCTAssertEqual(CopilotParser.parse("Suche nach PDF-Dateien und erstelle eine ZIP-Datei"), .packMask("*.PDF"))
        XCTAssertEqual(CopilotParser.parse("Find “Kanban and zip them”"), .searchSuggestion(.search, "Kanban and zip them", .partialName))
        for text in ["Find file Kanban and zip them", "Suche nach Datei „Kanban“ und erstelle eine ZIP Datei"] {
            guard case .packSearch(let search) = CopilotParser.parse(text) else { return XCTFail(text) }
            XCTAssertTrue(search.exact)
        }
    }

    func test_SearchZIP_ExplicitSelectionCannotBeReplacedByNameMatches() {
        for text in ["Suche nach Kanban und packe die markierten Dateien in eine ZIP-Datei",
                     "Suche nach Kanban und zip die ausgewählten Dateien", "Find Kanban and zip the selected files",
                     "Find Kanban and compress marked files into a ZIP"] {
            XCTAssertEqual(CopilotParser.parse(text), .invalidZIP, text)
            XCTAssertNil(CopilotParser.parse(text)?.pendingLocalAction)
        }
    }

    func test_SearchZIP_RejectsOtherScopesPathsAndCommandChains() {
        for text in ["Find files containing Kanban in the file contents and zip them",
                     "Suche nach Kanban mit Unterordnern und erstelle ein ZIP", "Find Kanban recursively and zip them",
                     "Suche nach Kanban und lösche sie und erstelle eine ZIP Datei", "Find * and zip them",
                     "Find ../Kanban and create a ZIP file", "Find text:Kanban and zip them", "Find all files and zip them",
                     "Find *.png. and zip them", "Find Kanban? and zip them"] {
            XCTAssertEqual(CopilotParser.parse(text), .invalidZIP, text)
        }
        for text in ["Find Kanban and zip them into /tmp/x.zip", "Find Kanban and zip them and delete them",
                     "Suche nach Kanban und erstelle eine ZIP Datei ohne Kopien", "Suche nach Kanban und verschiebe sie"] {
            XCTAssertNil(CopilotParser.parse(text)?.pendingLocalAction, text)
        }
    }

    func test_SearchZIP_MarkedFilesAreNotExtensions() {
        for text in ["zip die Dateien", "Zippe diese Dateien.", "Zip die markierten Dateien",
                     "Zip die Dateien als ZIP", "zip the files", "zip them", "zip these files", "zip marked files", "zip those files"] {
            XCTAssertEqual(CopilotParser.parse(text), .action(.packZip), text)
        }
        for word in ["die", "diese", "the", "these", "those"] {
            XCTAssertEqual(CopilotParser.parse("zip *." + word), .packMask("*." + word))
            XCTAssertEqual(CopilotParser.parse("zip all \(word) files"), .invalidZIP)
            XCTAssertNotEqual(CopilotParser.parse("select \(word) files"), .action(.markMask, "*." + word))
            XCTAssertNotEqual(CopilotParser.parse("select \(word) files and copy them"), .copyMask("*." + word, to: nil, markMatches: true))
        }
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
        XCTAssertEqual(Set(CopilotAction.allCases).subtracting(CopilotAction.modelActions),
                       [.openFolder, .viewFile, .editFile, .renameFile, .switchPanel])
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
