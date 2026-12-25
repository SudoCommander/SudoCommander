import Foundation
import UniformTypeIdentifiers

/// The menu includes local navigation. Models cannot select a folder or supply a path.
enum CopilotAction: String, CaseIterable, Codable {
    case copy, move, markMask, compare, newFolder, selectAll, unmark, invert, search, refresh
    case showFolderRight, showFolderLeft, sync, multiRename, packZip, quickFilter, showHidden, hideHidden
    case sortName, sortSize, sortDate, sortExtension, up, back, forward, newTab, swapTabs, openFolder

    case renameFile, viewFile, editFile, switchPanel

    /// File operations use a separate typed model argument and local role resolution.
    static let modelActions = allCases.filter { ![.openFolder, .renameFile, .viewFile, .editFile, .switchPanel].contains($0) }

    var isFilenameSearch: Bool { self == .search || self == .quickFilter }

    /// Only changes marks in the active list. Transfers and ZIP commands
    /// that also mark their matches still need both panels.
    var isSelectionOnly: Bool {
        switch self {
        case .markMask, .selectAll, .unmark, .invert: return true
        default: return false
        }
    }

    var supportsDirect: Bool {
        switch self {
        case .copy, .move, .newFolder, .markMask, .packZip: return true
        default: return false
        }
    }

    var title: String {
        switch self {
        case .renameFile: return String(localized: "Rename")
        case .viewFile: return String(localized: "View")
        case .editFile: return String(localized: "Edit")
        case .switchPanel: return String(localized: "Switch Panel")
        case .copy: return String(localized: "Open Copy Dialog…")
        case .move: return String(localized: "Open Move Dialog…")
        case .markMask: return String(localized: "Select by Pattern")
        case .compare: return String(localized: "Compare Directories")
        case .newFolder: return String(localized: "New Folder…")
        case .selectAll: return String(localized: "Select All")
        case .unmark: return String(localized: "Clear Selection")
        case .invert: return String(localized: "Invert File Selection")
        case .search: return String(localized: "Find Files…")
        case .refresh: return String(localized: "Reload Active Panel")
        case .showFolderRight: return String(localized: "Open Left Folder on the Right")
        case .showFolderLeft: return String(localized: "Open Right Folder on the Left")
        case .sync: return String(localized: "Synchronize Directories…")
        case .multiRename: return String(localized: "Rename Selected Items…")
        case .packZip: return String(localized: "Compress Selection as ZIP…")
        case .quickFilter: return String(localized: "Quick Filter")
        case .showHidden: return String(localized: "Show Hidden Files")
        case .hideHidden: return String(localized: "Hide Hidden Files")
        case .sortName: return String(localized: "Sort by Name")
        case .sortSize: return String(localized: "Sort by Size")
        case .sortDate: return String(localized: "Sort by Date")
        case .sortExtension: return String(localized: "Sort by Type")
        case .openFolder: return String(localized: "Open Folder")
        case .up: return String(localized: "Up One Level")
        case .back: return String(localized: "Go Back")
        case .forward: return String(localized: "Go Forward")
        case .newTab: return String(localized: "Duplicate Current Tab")
        case .swapTabs: return String(localized: "Swap Left and Right Folders")
        }
    }
}

/// Only a local search suggestion offers a choice of where to match the literal.
enum CopilotSearchMode {
    case partialName, content, exactName
}

/// Only local input can specify a navigation path. A search draft can be typed or explicitly adopted.
enum CopilotRequest: Equatable {
    case action(CopilotAction, String = "")
    case searchSuggestion(CopilotAction, String, CopilotSearchMode)
    case selectName(String, fallbackMask: String? = nil, exact: Bool = false)
    case selectionTransfer(CopilotAction, to: PanelSide)
    case file(CopilotFileIntent, previous: CopilotFileResult? = nil)
    case copyCurrent(singleFile: Bool, to: PanelSide? = nil)
    case copyFolder(String, to: String)
    case copyActiveFolder(String?, to: PanelSide? = nil, sentenceEnd: Bool = false)
    case copyFromPanel(String, PanelSide)
    case copyChosenFolder(FileItem.ID)
    case copyMask(String, to: PanelSide?, markMatches: Bool = false)
    case packMask(String, markMatches: Bool = false)
    case packSearch(CopilotZIPSearch)
    case navigate(String)
    case invalid, invalidSearch, invalidNavigation, invalidZIP, invalidSelection

    var canRefreshSearch: Bool {
        switch self {
        case .searchSuggestion: return true
        case .action(let action, let term): return action.isFilenameSearch && !term.isEmpty
        default: return false
        }
    }

    var localSelection: CopilotAction? {
        if case .selectName = self { return .markMask }
        guard case .action(let action, _) = self, action.isSelectionOnly else { return nil }
        return action
    }

    /// A typed command can be submitted while its local preview is loading.
    /// A ZIP still goes through the name dialog when direct mode is off.
    var pendingLocalAction: CopilotAction? {
        switch self {
        case .navigate: return .openFolder
        case .selectName: return .markMask
        case .action(.markMask, let mask) where !mask.isEmpty: return .markMask
        case .packMask, .packSearch, .action(.packZip, ""): return .packZip
        case .action(let action, "") where [.openFolder, .up, .back, .forward].contains(action): return action
        default: return nil
        }
    }

    var isCopy: Bool {
        switch self {
        case .action(.copy, ""), .selectionTransfer(.copy, _), .copyCurrent, .copyFolder, .copyActiveFolder,
             .copyMask, .copyFromPanel, .copyChosenFolder:
            return true
        default: return false
        }
    }

    static func quickAction(_ action: CopilotAction, marked: Bool) -> Self {
        switch action {
        case .copy: return .copyCurrent(singleFile: false)
        case .move where !marked: return .file(.init(kind: .move))
        default: return .action(action)
        }
    }

    var canQueueCopy: Bool {
        if case .file(let intent, _) = self { return intent.kind == .copy && ![.result, .archive, .last].contains(intent.source) }
        if case .copyFromPanel = self { return false }
        return isCopy
    }
}

/// A small, whole-command grammar. No command chaining, shell expansion or inferred file paths.
enum CopilotParser {
    private static let phrases: [CopilotAction: [String]] = [
        .copy: ["auswahl kopieren", "kopiere die auswahl", "kopiere die markierung", "kopiere auswahl",
                "markierte dateien kopieren", "kopiere markierte dateien", "kopiere die markierten dateien",
                "kopiere alle markierten dateien", "kopiere alle markierten", "kopiere alle ausgewählten dateien",
                "kopiere die ausgewählten dateien", "kopiere die markierten", "kopiere sie", "kopiere diese dateien",
                "copy selection", "copy the selection", "copy selected files", "copy the selected files",
                "copy all selected files", "copy the marked files", "copy marked files", "copy them", "copy these files"],
        .move: ["verschieben", "auswahl verschieben", "verschiebe die auswahl", "verschiebe die markierung",
                "verschiebe auswahl", "markierte dateien verschieben",
                "move", "move selection", "move the selection", "move selected files"],
        .compare: ["vergleichen", "ordner vergleichen", "verzeichnisse vergleichen", "vergleiche die ordner",
                   "vergleiche beide ordner", "vergleiche ordner", "compare", "compare folders", "compare directories"],
        .newFolder: ["neuer ordner", "ordner anlegen", "ordner erstellen", "neuen ordner erstellen", "neuen ordner anlegen",
                     "new folder", "create folder", "create a folder", "create a new folder"],
        .selectAll: ["alles markieren", "alle markieren", "markiere alle", "markiere alles", "alles auswählen", "select all"],
        .unmark: ["auswahl aufheben", "markierung aufheben", "markierungen aufheben", "alle demarkieren",
                  "deselect all", "unmark all", "clear selection"],
        .invert: ["auswahl umkehren", "markierung umkehren", "markierungen umkehren", "dateimarkierung umkehren",
                  "invert selection", "invert file selection"],
        .markMask: ["nach maske markieren", "nach dateimaske markieren", "nach muster markieren", "select by pattern", "mark by mask"],
        .search: ["suche", "suchen", "suche öffnen", "dateisuche öffnen", "dateien suchen", "search", "find", "find files"],
        .refresh: ["aktualisieren", "neu laden", "panel aktualisieren", "aktives panel neu laden", "refresh", "refresh panel",
                   "reload", "reload active panel"],
        .showFolderRight: ["linken ordner rechts öffnen", "zeige den linken ordner auch rechts", "links nach rechts spiegeln",
                           "open left folder on the right", "show left folder on the right"],
        .showFolderLeft: ["rechten ordner links öffnen", "zeige den rechten ordner auch links", "rechts nach links spiegeln",
                          "open right folder on the left", "show right folder on the left"],
        .sync: ["synchronisieren", "ordner synchronisieren", "synchronisiere beide ordner", "verzeichnisse synchronisieren",
                "sync", "sync folders", "synchronize folders", "synchronize directories"],
        .multiRename: ["mehrfach umbenennen", "mehrfachumbenennung", "auswahl umbenennen", "markierte dateien umbenennen",
                       "rename selected items", "rename selection", "batch rename", "multi rename"],
        .packZip: ["zip erstellen", "zip packen", "auswahl packen", "auswahl als zip packen", "auswahl in ein archiv packen",
                   "packe die auswahl als zip", "zip selection", "zip selected files", "zip all selected files",
                   "create zip", "compress selection as zip", "pack zip"],
        .quickFilter: ["schnellfilter öffnen", "schnellfilter", "suchfeld öffnen", "filtern",
                       "quick filter", "open quick filter", "filter"],
        .showHidden: ["versteckte dateien einblenden", "versteckte dateien anzeigen", "zeige versteckte dateien an",
                      "zeige versteckte dateien", "show hidden files"],
        .hideHidden: ["versteckte dateien ausblenden", "blende versteckte dateien aus", "versteckte dateien verbergen",
                      "hide hidden files"],
        .sortName: ["nach name sortieren", "nach namen sortieren", "sortiere nach name", "sortiere nach namen", "sort by name"],
        .sortSize: ["nach größe sortieren", "sortiere nach größe", "sort by size"],
        .sortDate: ["nach datum sortieren", "sortiere nach datum", "sort by date", "sort by modification date"],
        .sortExtension: ["nach typ sortieren", "nach dateityp sortieren", "sortiere nach typ", "sortiere nach dateityp",
                         "nach endung sortieren", "sort by extension", "sort by type"],
        .up: ["nach oben", "eine ebene höher", "übergeordneten ordner öffnen", "go up", "up", "up one level", "parent folder"],
        .back: ["zurück", "gehe zurück", "im verlauf zurückgehen", "back", "go back"],
        .forward: ["vorwärts", "gehe vorwärts", "im verlauf vorwärtsgehen", "forward", "go forward"],
        .newTab: ["neuer tab", "tab duplizieren", "aktuellen tab duplizieren", "new tab", "duplicate current tab", "duplicate tab"],
        .swapTabs: ["seiten tauschen", "ordner tauschen", "tabs tauschen", "tausche die seiten", "tabs beider seiten tauschen",
                    "swap tabs", "swap sides", "swap folders", "swap left and right folders"]
    ]

    private static func commandText(_ text: String) -> String {
        var command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let prefix = command.range(of: #"^(?:bitte|please),?\s+"#, options: [.regularExpression, .caseInsensitive]) {
            command.removeSubrange(prefix)
        }
        let polite = #"^(?:kannst du|könntest du|could you|can you)\s+(?:(?:bitte|please)\s+)?"#
        if let prefix = command.range(of: polite, options: [.regularExpression, .caseInsensitive]) {
            let request = String(command[prefix.upperBound...])
            if isSearchRequest(request) {
                // Only an explicit question prefix disambiguates a final ? after a wildcard.
                return request.contains("*") && request.last == "?" ? String(request.dropLast()) : request
            }
            let body = request.last == "?" ? String(request.dropLast()) : request
            if request.utf8.count <= 1024, let copy = politeCopy(body) { return copy }
            if isNavigation(request) || isZIPRequest(request) || isFolderCopy(request) {
                command = body
            }
        }
        return command
    }

    static func parse(_ text: String) -> CopilotRequest? {
        var command = commandText(text)
        guard !command.isEmpty else { return nil }
        let navigation = isNavigation(command)
        guard command.utf8.count <= 1024 else {
            return oversizedRequest(command, navigation: navigation)
        }
        if let intent = CopilotFileIntent.parse(text) { return .file(intent) }
        // A trailing period may belong to a real folder name or a literal wildcard.
        if isFolderCopy(command) { return folderCopy(command) }
        let original = command
        if command.last == "." || command.last == "!", !command.contains("*"), !command.contains("?") {
            command.removeLast()
        }
        let lower = command.lowercased()
        if let action = phrases.first(where: { $0.value.contains(lower) })?.key {
            return .action(action)
        }
        if navigation { return folderNavigation(original) }
        if isSearchRequest(command) { return searchZIP(command) ?? filenameSearch(command) }
        if let folder = namedFolder(command) { return folder }
        if let file = fileRequest(command) { return file }
        // "summary suchen" is as specific as "suche summary". Keep open
        // questions such as "Wie kann ich suchen?" on the advice path.
        if let term = captures(#"(?:nach +)?("[^"]+"|„[^“]+“|“[^”]+”|\S+) +suchen\??"#, in: command)?.first {
            if lower.hasSuffix("?"), phrases[.search]?.contains(String(lower.dropLast())) == true { return .action(.search) }
            if ["wie", "wo", "wonach", "was", "wer", "warum", "wann", "wieso", "womit"].contains(term.lowercased()) { return nil }
            return filenameSearch("suche nach \(term)")
        }
        return nil
    }

    private static func fileRequest(_ command: String) -> CopilotRequest? {
        let fileCommand = trimmingMaskPunctuation(command)
        if let copy = maskCopy(fileCommand) { return copy }
        if let copy = shortFolderCopy(fileCommand) { return copy }
        for pattern in [#"(?:markiere|mark|select)\s+(.+)"#, #"(.+)\s+markieren"#] {
            guard let raw = captures("(?s)" + pattern, in: command)?.first else { continue }
            let token = raw.replacingOccurrences(of: #"^(?:alle|all|nach\s+(?:maske|muster)|by\s+(?:mask|pattern))\s+"#,
                                                 with: "", options: [.regularExpression, .caseInsensitive])
            // Accept a split extension only in a selection, never in a write command.
            let joined = captures(#"\.\s+([\p{L}\p{N}]+)(?:[ -]dateien| files)?"#, in: token)?.first
            let mask = fileMask(joined ?? token)
            // Explicit masks, plural scopes and file types retain their existing semantics.
            if let mask, joined != nil || token != raw || token.contains("*") || token.contains("?")
                || token.lowercased().hasSuffix("dateien") || token.lowercased().hasSuffix(" files") {
                return .action(.markMask, mask)
            }
            if isZIPRequest(fileCommand) { return maskZIP(fileCommand) }
            if token.hasPrefix(". ") { return .invalidSelection }
            return namedSelection(raw, fallbackMask: mask)
        }
        return isZIPRequest(fileCommand) ? maskZIP(fileCommand) : nil
    }

    /// Only typed selection commands may refer to a name in the visible listing.
    private static func namedSelection(_ token: String, fallbackMask: String?) -> CopilotRequest {
        guard let name = component(token),
              name.range(of: #"\b(?:und|and)\s+(?:dann|then|copy|kopiere|move|verschiebe|lösche|delete)\b"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return .invalidSelection }
        return .selectName(name, fallbackMask: fallbackMask)
    }

    private static func oversizedRequest(_ command: String, navigation: Bool) -> CopilotRequest? {
        if navigation { return .invalidNavigation }
        if isZIPRequest(command) { return .invalidZIP }
        if command.range(of: #"^(?:markiere|mark|select)\s|\smarkieren$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return .invalidSelection
        }
        return isSearchRequest(command) ? .invalidSearch : nil
    }

    /// Classify before checking syntax. An invalid path must never become a model
    /// question or a request to share the current directory listing.
    private static func isNavigation(_ text: String) -> Bool {
        let start = #"^(?:(?:wechsle|wechsel(?:e|n)?|geh(?:e|en)?|spring(?:e)?|öffne|oeffne|verlasse|navigiere|cd|go|enter|leave|open)\b"#
            + #"|(?:change|switch|navigate)\s+(?:directory|folder|to)\b"#
            + #"|(?:in|zum|zu|aus|raus|heraus)\s+(?:(?:den|dem|das|der|diesem|dieses)\s+)?(?:ordner|verzeichnis|pfad|unterordner)\b"#
            + #"|(?:raus|heraus)\b|(?:in|zu|zum)\s+(?:(?:\.\.?|~)?/|\S.*\s(?:wechseln|gehen)\b)"#
            + #"|(?:\.\.?|~)?/|(?:\.\.|~)$|(?:smb|sftp|ssh|file|ftp)://|\\\\)"#
        return text.range(of: start, options: [.regularExpression, .caseInsensitive]) != nil || looksLikePath(text)
    }

    private static func looksLikePath(_ text: String) -> Bool {
        guard text.contains("/") else { return false }
        if let first = text.first, "\"'„“".contains(first) { return true }
        return text.prefix(while: { !$0.isWhitespace }).contains("/")
    }

    private static func folderNavigation(_ command: String) -> CopilotRequest {
        let verb = #"(?:wechsle|wechsel(?:e|n)?|geh(?:e|en)?|spring(?:e)?|navigiere)"#
        let exitFolder = #"(?:aus +(?:dem +|diesem +)?(?:ordner|verzeichnis)(?: +(?:heraus|raus)(?:wechseln|gehen)?)?"#
            + #"|(?:raus|heraus)(?: +aus +(?:dem +)?(?:ordner|verzeichnis))?|(?:eine +)?ebene +(?:höher|hoch)|nach +oben"#
            + #"|(?:in +(?:den +|das +)?|zum +)?übergeordnete[nms]? +(?:ordner|verzeichnis))"#
        let up = #"(?:\#(verb) +)?\#(exitFolder)(?: +(?:wechseln|gehen))?|verlasse +(?:den +|das +)?(?:ordner|verzeichnis)"#
            + #"|(?:leave|go +out +of) +(?:(?:the|this) +)?(?:current +)?(?:folder|directory)"#
            + #"|go +(?:to +(?:the +)?parent(?: +(?:folder|directory))?|up +one +(?:level|folder))"#
        if captures(#"(?:\#(up))[.!]?"#, in: command) != nil { return .action(.up) }
        let noun = #"(?:(?:den|das|dem) +)?(?:ordner|unterordner|verzeichnis|pfad)"#
        let english = #"(?:(?:the|this) +)?(?:folder|directory|path)"#
        let selected = #"(?:(?:\#(verb) +)?in +|öffne +|oeffne +)(?:(?:den|das) +)?(?:markierten? +)?(?:ordner|verzeichnis)(?: +wechseln)?"#
            + #"|(?:open|enter|go +to) +(?:the +)?(?:selected +)?(?:folder|directory)"#
        if captures(#"(?:\#(selected))[.!]?"#, in: command) != nil { return .action(.openFolder) }
        // Preserve literal dots in cd and explicit paths, including "..".
        if let raw = captures(#"cd +(.+)"#, in: command)?.first { return navigationPath(raw) }
        if let raw = captures(#"((?:\.\.?|~)?/.*|~|\.\.)"#, in: command)?.first { return navigationPath(raw) }
        let patterns = [
            #"(?:in|zu|zum) +(?:\#(noun) +)?(.+?) +(?:wechseln|gehen)[.!]?"#,
            #"(?:\#(verb) +(?:in|ins|zu|zum|nach)|öffne|oeffne) +(?:\#(noun) +)?(.+)"#,
            #"(?:go +(?:to|into)|switch +to|navigate +to|change +(?:directory|folder) +to|enter|open) +(?:\#(english) +)?(.+)"#,
            #"(?:in|zu|zum) +\#(noun) +(.+)"#
        ]
        for pattern in patterns {
            if var raw = captures(pattern, in: command)?.first {
                if !raw.contains("/"), raw != "..", raw != ".", raw.last == "." || raw.last == "!" {
                    raw.removeLast()
                }
                return navigationPath(raw)
            }
        }
        return looksLikePath(command) ? navigationPath(command) : .invalidNavigation
    }

    private static func navigationPath(_ raw: String) -> CopilotRequest {
        var path = raw
        let pairs: [Character: Character] = ["\"": "\"", "„": "“", "“": "”", "'": "'"]
        if let first = path.first, let end = pairs[first] {
            if path.last == "." || path.last == "!" { path.removeLast() }
            guard path.count > 2, path.last == end else { return .invalidNavigation }
            path = String(path.dropFirst().dropLast())
        } else {
            let chaining = #"\s+(?:und|and|then|dann|danach)\s+"#
            guard !["pfad", "den pfad", "path", "the path", "den", "das", "dem", "the"].contains(path.lowercased()),
                  path.range(of: chaining, options: [.regularExpression, .caseInsensitive]) == nil else { return .invalidNavigation }
        }
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\\:*?;\"<>|$`"))
        guard !path.isEmpty, !path.hasPrefix("//"), !path.hasPrefix("~") || path == "~" || path.hasPrefix("~/"),
              path.unicodeScalars.allSatisfy({ !forbidden.contains($0) && $0.properties.generalCategory != .format }),
              path.split(separator: "/").allSatisfy({ $0.utf8.count <= 255 }) else { return .invalidNavigation }
        if path == ".." || path == "../" { return .action(.up) }
        return .navigate(path)
    }

    private static func isSearchRequest(_ command: String) -> Bool {
        guard let verb = command.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return false }
        // "Find out how …" is a question, with or without a polite prefix.
        let question = #"^(?:find +out,? +(?:how|what|when|where|why|which|who|whose|whether|if)"#
            + #"|finde? +heraus,? +(?:wie|was|wann|wo|warum|welche[rnms]?|wer|wessen|ob))\b"#
        if command.range(of: question, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return ["such", "suche", "find", "finde", "search"].contains(verb.lowercased())
            || command.range(of: #"^fuzzy +search\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Keep a typed search local even when a path or a combination of commands
    /// is unsupported. Changing the search scope must be visible in the preview.
    private static func filenameSearch(_ command: String, forZIP: Bool = false) -> CopilotRequest {
        let start = #"(?:such(?:e)?(?: +nach)?|find(?:e)?|(?:fuzzy +)?search(?: +for)?) +(.+)"#
        guard var term = captures(start, in: command)?.first else { return .invalidSearch }
        if !forZIP {
            if term.last == "?", !term.contains("*") { term.removeLast() }
            if term.contains("*"), term.last == "." || term.last == "!" { term.removeLast() }
        }
        var action = CopilotAction.search
        let folder = #"(?:im (?:aktuellen|aktiven|gleichen) (?:ordner|verzeichnis)|in diesem (?:ordner|verzeichnis)|"#
            + #"in (?:this|the (?:current|active)) (?:folder|directory))"#
        let nested = #"(?:und (?:in )?(?:(?:den|allen) )?unterordnern?|(?:inkl(?:usive|\.)?|mit) (?:allen )?unterordnern?|"#
            + #"(?:and|including) (?:all |its )?subfolders)"#
        if let part = captures(#"(.+?),? (?:\#(folder) )?(?:\#(nested)|rekursiv|recursively)"#, in: term)?.first {
            guard !forZIP else { return .invalidZIP }
            term = part
        } else if let part = captures(#"(.+?),? (?:(?:nur )?\#(folder)(?: only)?|ohne unterordner|without subfolders)"#,
                                       in: term)?.first {
            term = part
            action = .quickFilter
        }

        let fuzzy = captures(#"(?:unscharf|fuzzy)(?: +(?:nach|for))? +(.+)"#, in: term)?.first
        let explicit = fuzzy != nil || command.lowercased().hasPrefix("fuzzy ")
        if let fuzzy { term = fuzzy }
        if let suggestion = searchSuggestion(term, action: action) { return suggestion }
        guard let argument = searchArgument(term) else { return phraseSuggestion(term, action: action) }
        guard CopilotFilenameSearch(argument) != nil else { return .invalidSearch }
        // Quoting a ZIP search term groups words. "Find file …" or a full
        // filename still requests an exact match, as in an ordinary search.
        let phrase = (forZIP || argument.contains(" ")) && literalName(term) == argument
        let article = captures(#"(?:die|der|das|the|eine|einer) +(.+)"#, in: term)?.first == argument
        if (explicit && !argument.contains("*")) || ((argument == term || phrase || article) && !argument.contains(".")) {
            return .searchSuggestion(action, argument, .partialName)
        }
        return .action(action, argument)
    }

    /// Only offer a plain phrase for a short sequence of words. Keep compound
    /// instructions and unrecognised scopes local and ask for clarification.
    private static func plainPhrase(_ term: String) -> String? {
        let words = term.lowercased().split(separator: " ")
        let reserved: Set<Substring> = [
            "and", "then", "or", "und", "dann", "danach", "oder", "with", "without", "mit", "ohne", "in", "im", "von",
            "nach", "for", "all", "alle", "allen", "die", "den", "der", "the", "file", "files", "datei", "dateien",
            "folders", "folder", "ordner", "documents", "dokumente", "containing", "contain", "enthalten", "fuzzy", "unscharf",
            "move", "delete", "remove", "copy", "rename", "verschiebe", "lösche", "kopiere", "benenne",
            "from", "before", "after", "since", "than", "vom", "vor", "seit", "als", "extension", "endung"
        ]
        guard (2...6).contains(words.count), words.allSatisfy({ word in
            !reserved.contains(word) && word.contains(where: { $0.isLetter || $0.isNumber })
                && word.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }
        }) else { return nil }
        return term
    }

    private static func phraseSuggestion(_ term: String, action: CopilotAction) -> CopilotRequest {
        guard let phrase = plainPhrase(term), CopilotFilenameSearch(phrase, suggestion: .partialName) != nil else {
            return .invalidSearch
        }
        return .searchSuggestion(action, phrase, .partialName)
    }

    /// Match the whole clause so a second instruction cannot be silently dropped.
    private static func searchSuggestion(_ term: String, action: CopilotAction) -> CopilotRequest? {
        let files = #"(?:(?:allen?|all|die|the) +)?(?:dateien|files|dokumenten?|documents)"#
        let clause = captures(#"\#(files),? +(.+)"#, in: term)?.first ?? term
        let suffix = #"(?:mit +(?:der +)?(?:datei)?endung|with +(?:the +)?extension) +\.?([\p{L}\p{N}]+)"#
        if clause != term, let ext = captures(suffix, in: clause)?.first {
            let mask = "*." + ext
            return CopilotFilenameSearch(mask) == nil ? .invalidSearch : .action(action, mask)
        }
        let name = #"(?:im +(?:datei)?namen|in +(?:(?:the|their) +)?(?:file ?)?names?)"#
        let content = #"(?:im +(?:datei)?inhalt|in +(?:(?:the|their) +)?(?:file +)?contents?)"#
        let contains = #"(?:that +)?contain(?:s|ing)?"#
        let prefix = #"(?:(?:die|mit|with|\#(contains)) +)?"#
        var patterns: [(String, CopilotSearchMode)] = [
            (#"(?:\#(content)|file +contents?) +(?:nach|for) +(.+)"#, .content),
            (#"\#(prefix)(.+?) +\#(content)(?: +enthalten)?"#, .content),
            (#"die +\#(content) +(.+?) +enthalten"#, .content),
            (#"(?:mit +(?:dem +)?(?:datei)?inhalt|whose +contents? +contains?) +(.+)"#, .content),
            (#"\#(name) +(?:nach|for) +(.+)"#, .partialName),
            (#"\#(prefix)(.+?) +\#(name)(?: +enthalten)?"#, .partialName),
            (#"die +\#(name) +(.+?) +enthalten"#, .partialName),
            (#"deren +(?:datei)?name +(.+?) +enthält"#, .partialName),
            (#"die +(.+?) +enthalten"#, .partialName),
            (#"(?:whose +(?:file ?)?names? +contains?|\#(contains)) +(.+)"#, .partialName),
            (#"in +\#(files) +nach +(.+)"#, .partialName),
            (#"\*(.+)\*"#, .partialName)
        ]
        if clause != term {
            patterns.append((#"(?:mit +(?:dem +)?(?:datei)?namen|with +(?:the +)?(?:file +)?name) +(.+)"#, .partialName))
            patterns.append((#"(?:mit|with) +(.+)"#, .partialName))
        }
        for (pattern, mode) in patterns {
            guard let token = captures(pattern, in: clause)?.first else { continue }
            guard let literal = literalName(token) ?? plainPhrase(token), CopilotFilenameSearch(literal, suggestion: mode) != nil else {
                return .invalidSearch
            }
            return .searchSuggestion(action, literal, mode)
        }
        return nil
    }

    private static func searchArgument(_ term: String) -> String? {
        // Optional prefixes can become the entire argument when a name is
        // missing. Quoted names and explicit file types stay unambiguous.
        let articles = #"(?:allen?|all|die|der|das|the|eine|einer)"#
        guard captures(#"nach|for|\#(articles)"#, in: term) == nil else { return nil }
        let input = captures(#"\#(articles) +(.+)"#, in: term)?.first ?? term
        let named = captures(#"(?:datei(?: namens)?|file(?: named)?|files named) (.+)"#, in: input)?.first
            ?? captures(#"(.+) (?:datei|file)"#, in: input)?.first
        if let named { return literalName(named) }
        let group = captures(#"(.+?)[ -](?:dateien|dokumenten?|files|documents)"#, in: input)?.first
        let value = group ?? input
        if let ext = captures(#"(?:\*)?\.([\p{L}\p{N}]+)"#, in: value)?.first { return "*." + ext }
        let vague = ["word", "excel", "powerpoint", "datei", "dateien", "dokumente", "file", "files", "unscharf", "fuzzy",
                     "documents", "folders", "ordner", "bilder", "images", "all", "alle", "alles"]
        guard !vague.contains(value.lowercased()) else { return nil }
        if group != nil || term.lowercased().hasPrefix("all") && term != input {
            return fileMask(value)
        }
        return literalName(value)
    }

    private static func literalName(_ token: String) -> String? {
        if token.first == "“", token.last == "”" { return String(token.dropFirst().dropLast()) }
        guard let name = component(token), name != token || !name.contains(" ") else { return nil }
        return name
    }

    private static let copyPrefix = #"(?:kopiere? +(?:den +)?ordner|copy +(?:the +)?folder)"#
    private static let copyToken = #"(?:"[^"]+"|„[^“]+“|“[^”]+”|[^"„“”]+?)"#
    private static let sourceSide = #"(?:von +(?:links|rechts)|from +(?:the +)?(?:left|right))"#
    private static let copySource = #"(\#(copyToken)(?: +\#(sourceSide))?)"#

    private static func politeCopy(_ body: String) -> String? {
        let subject = captures(#"(.+?) +kopieren[.!]?"#, in: body)?.first
        let command = subject.map { "Kopiere \($0)" } ?? body
        if isFolderCopy(command) { return command }
        let transfer = maskCopy(command)
        if case .copyCurrent = transfer { return command }
        guard shortFolderCopy(command) != nil, transfer == nil else { return nil }
        return command
    }

    /// Only a direction can disambiguate a short request. Existing selection
    /// and mask commands take precedence. Resolve one exact directory locally.
    private static func shortFolderCopy(_ command: String) -> CopilotRequest? {
        let direction = #"(?:nach +|to +(?:the +)?)(links|rechts|left|right)[.!]?"#
        guard let parts = captures(#"(?:kopiere?|copy) +\#(copySource) +\#(direction)"#, in: command) else { return nil }
        let vague = #"^(?:alle?|alles|die|den|das|the|these|those|meine|my|auswahl|selection|them|sie|markierte\w*|selected)(?: |$)"#
        let reference = #"^(?:ihn|ihm|ihnen|es|diesen?|dieser|dieses|deren|beide|it|this|that|both|everything|marked|files?)(?: |$)"#
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        guard !parts[0].contains("."), parts[0].range(of: vague, options: options) == nil,
              parts[0].range(of: reference, options: options) == nil else { return nil }
        return directedFolder(parts[0], to: parts[1])
    }

    private static func isFolderCopy(_ command: String) -> Bool {
        command.range(of: #"^\#(copyPrefix)(?: |[.!]?$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func folderCopy(_ command: String) -> CopilotRequest {
        if captures(copyPrefix + "[.!]?", in: command) != nil { return .copyActiveFolder(nil) }
        guard let input = captures(#"\#(copyPrefix) +(.+)"#, in: command)?.first else { return .invalid }
        if let direction = captures(#"(?:nach|to) +(.+)"#, in: input)?.first {
            return directedCopy(nil, to: direction)
        }
        let opposite = #"(?:auf die andere seite|ins andere panel|in das andere panel)[.!]?"#
        if captures(opposite, in: input) != nil { return .copyActiveFolder(nil) }
        if let source = captures(#"\#(copySource) +\#(opposite)"#, in: input)?.first {
            return directedFolder(source, to: nil)
        }
        if let parts = captures(#"\#(copySource) +(?:nach|to) +(.+)"#, in: input) {
            return directedFolder(parts[0], to: parts[1])
        }
        guard let name = copyComponent(input), !name.hasPrefix(".") else { return .invalid }
        // Prefer a literal entry. A final "." or "!" can also end a sentence.
        let punctuation = input == name && (name.last == "." || name.last == "!")
        return .copyActiveFolder(name, sentenceEnd: punctuation)
    }

    private static func directedFolder(_ source: String, to destination: String?) -> CopilotRequest {
        let side = source.range(of: #"(?:^| +)\#(sourceSide)$"#, options: [.regularExpression, .caseInsensitive])
        let token = side.map { String(source[..<$0.lowerBound]) } ?? source
        let name = copyComponent(token)
        guard token.isEmpty || (name != nil && name?.hasPrefix(".") == false) else { return .invalid }
        let request = destination.map { directedCopy(name, to: $0) } ?? .copyActiveFolder(name)
        guard let side else { return request }
        let origin = source[side].lowercased()
        let fromLeft = origin.hasSuffix("links") || origin.hasSuffix("left")
        let opposite: PanelSide = fromLeft ? .right : .left
        guard case .copyActiveFolder(_, let target, _) = request, target == nil || target == opposite else { return .invalid }
        guard let name else { return .copyActiveFolder(nil, to: opposite) }
        return .copyFromPanel(name, fromLeft ? .left : .right)
    }

    private static func directedCopy(_ name: String?, to destination: String) -> CopilotRequest {
        guard let target = copyComponent(destination) else { return .invalid }
        let direction = destination.last == "." || destination.last == "!" ? String(destination.dropLast()) : destination
        switch direction.lowercased() {
        case "links", "left", "the left": return .copyActiveFolder(name, to: .left)
        case "rechts", "right", "the right": return .copyActiveFolder(name, to: .right)
        case "the other side", "the other panel": return .copyActiveFolder(name)
        default: return name.map { .copyFolder($0, to: target) } ?? .invalid
        }
    }

    private static func copyComponent(_ raw: String) -> String? {
        if raw.first == "“", raw.last == "”" { return component("\"\(raw.dropFirst().dropLast())\"") }
        guard let name = component(raw), !name.contains("”") else { return nil }
        // Keep conjunctions inside real names. Never execute part of an instruction.
        let qualifier = #"\b(?:nicht|not|never|dann|then|except|außer|(?:und|and) +(lösche?|verschiebe?|delete|move|copy|kopiere?))\b"#
        if name == raw, raw.range(of: qualifier, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        return name
    }

    private static func namedFolder(_ command: String) -> CopilotRequest? {
        for pattern in [#"lege (?:den |einen )?ordner (.+) an"#, #"erstelle (?:den |einen )?ordner (.+)"#,
                        #"create (?:a |the )?(?:new )?folder (?:named )?(.+)"#, #"new folder (.+)"#] {
            guard let token = captures(pattern, in: command)?.first else { continue }
            guard let name = component(token), validFolderName(name) else { return .invalid }
            if token == name, name.range(of: #"\s(und|and|in|unter|nach|to|then|dann|with|mit)\s"#,
                                         options: [.regularExpression, .caseInsensitive]) != nil {
                return .invalid
            }
            return .action(.newFolder, name)
        }
        return nil
    }

    /// One visible component, never a path, wildcard, disguised extension or control sequence.
    static func validFolderName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."), !name.hasSuffix("."),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/\\:*?;\"<>|"))
        return name.unicodeScalars.allSatisfy { !forbidden.contains($0) && $0.properties.generalCategory != .format }
    }

    private static func trimmingMaskPunctuation(_ command: String) -> String {
        var input = command
        // A period after "copy them" is punctuation. A period in "*.pdf."
        // belongs to the pattern and must never widen its set of matches.
        if input.contains("*") || input.contains("?"), input.last == "." || input.last == "!",
           let last = input.split(separator: " ").last, !last.contains("*"), !last.contains("?") {
            input.removeLast()
        }
        return input
    }

    private static let zipVerb = #"(?:verpacke?|packe?|komprimiere?|zippe?|zip|compress)"#
    private static let archive = #"zip(?:[ -]?(?:paket|archiv|datei|archive|file|package))?"#
    private static let createVerb = #"(?:erstelle?|erzeuge?|mache?|create|make)"#
    private static let createZIP = #"\#(createVerb) +(?:(?:dann|then) +)?(?:daraus +)?(?:(?:ein|eine|a|one) +)?\#(archive)(?: +from them)?"#
    private static let zipSuffix = #"(?: +(?:in|als|zu|into|as) +(?:(?:ein|eine|einem|einer|a|one) +)?\#(archive))?"#
    private static let zipReferences = #"\#(zipVerb) +(?:sie|diese|(?:die|diese) +dateien|"#
        + #"them|(?:the|these|those) +files)\#(zipSuffix)"#
    private static let zipMarks = #"\#(zipVerb) +(?:(?:(?:die|diese) +)?(?:markierten?|ausgewählten?) +dateien|"#
        + #"(?:(?:the|these|those) +)?(?:selected|marked) +files)\#(zipSuffix)"#

    static func explicitlyMarkedZIP(_ text: String) -> Bool {
        captures(#"\#(zipMarks)[.!?]?"#, in: commandText(text)) != nil
    }

    /// An explicit file search followed by ZIP keeps the scope of the standalone
    /// search. The result card, never completion of the scan, authorizes a ZIP.
    static func archiveSearch(_ text: String, command: CopilotRequest?) -> CopilotRequest? {
        guard text.utf8.count <= 1024 else { return nil }
        let input = commandText(text)
        if command == nil {
            let ext = #"((?:\*?\.)?[\p{L}\p{N}]+)"#
            let german = #"(?:kannst du |könntest du |bitte )?(?:bitte )?aus allen \#(ext)[ -]dateien "#
                + #"(?:ein|eine) zip(?:[ -]?(?:datei|archiv))? (?:machen|erstellen)[.!?]?"#
            let english = #"(?:(?:can|could) you )?(?:please )?(?:create|make) a zip(?: file| archive)? "#
                + #"(?:of|from) all \#(ext) files[.!?]?"#
            guard let token = (captures(german, in: input) ?? captures(english, in: input))?.first,
                  token.contains(".") || UTType(filenameExtension: token.lowercased())?.isDeclared == true,
                  let mask = searchArgument("all \(token) files"), mask.hasPrefix("*."),
                  CopilotFilenameSearch(mask) != nil else { return nil }
            return .action(.search, mask)
        }
        guard isSearchRequest(input), let parts = archiveParts(input) else { return nil }
        let query = filenameSearch(parts[0], forZIP: true)
        switch (command, query) {
        case (.packMask(let mask, false), .action(let scope, _)): return .action(scope, mask)
        case (.packSearch, .searchSuggestion(_, _, .partialName)):
            // A short name such as "Find Kanban and zip them" keeps the visible-list scope.
            let explicit = #"^(?:suche?(?: +nach)?|finde?|search(?: +for)?) +"#
                + #"(?:(?:all|allen?|die|the) +)?(?:files|dateien|documents|dokumenten?)[ ,]"#
            guard parts[0].range(of: explicit, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
            return query
        default: return nil
        }
    }

    private static func archiveParts(_ command: String) -> [String]? {
        let pattern = #"(.+?),? +(?:und|and) +(?:(?:dann|then) +)?(\#(createZIP)|\#(zipReferences)|\#(zipMarks))[.!?]?"#
        return captures(pattern, in: command)
    }

    private static func searchZIP(_ command: String) -> CopilotRequest? {
        guard let parts = archiveParts(command) else { return nil }
        // "Find X and zip the marked files" describes two potentially different sets.
        guard captures(zipMarks, in: parts[1]) == nil else { return .invalidZIP }
        let request = filenameSearch(parts[0], forZIP: true)
        if case .action(_, let mask) = request, mask.hasPrefix("*.") {
            // Adjectives and pronouns in a combined request are not file types.
            // Keep custom extensions available with a literal dot or wildcard.
            guard explicitFileType(mask, in: parts[0]) else { return .invalidZIP }
            return .packMask(mask)
        }
        guard let match = CopilotZIPSearch(request) else { return .invalidZIP }
        return .packSearch(match)
    }

    private static func explicitFileType(_ mask: String, in text: String) -> Bool {
        guard mask.hasPrefix("*.") else { return false }
        let ext = String(mask.dropFirst(2)).lowercased()
        return text.lowercased().contains("." + ext) || UTType(filenameExtension: ext)?.isDeclared == true
    }

    private static func isZIPRequest(_ command: String) -> Bool {
        let start = #"^(?:\#(zipVerb)\b|(?:markiere|mark|select)\b.*?\b(?:und|and) +(?:(?:dann|then) +)?"#
            + #"(?:\#(zipVerb)\b|\#(createVerb)\b.*?\b\#(archive)\b)"#
            + #"|alle\b.*?\b(?:verpacken|packen|zippen|komprimieren)\b)"#
        return command.range(of: start, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Resolve a single typed file pattern locally. An unsupported qualifier
    /// must never fall back to a model suggestion to pack the existing marks.
    private static func maskZIP(_ command: String) -> CopilotRequest {
        // Articles and pronouns refer to marks. Never turn "die" or "the" into an extension.
        if captures(#"(?:\#(zipReferences)|\#(zipMarks))\??"#, in: command) != nil { return .action(.packZip) }
        let suffix = zipSuffix
        let group = #"([\p{L}\p{N}._*?-]+)(?: +(?:dateien|files))?"#
        let scope = #"(?:alle +|all +|(?=[*.?])|(?=\S+[ -](?:dateien|files)\b))"#
        let create = #"(?:markiere|select|mark) +\#(scope)\#(group),? +(?:und|and) +(?:(?:dann|then) +)?\#(createZIP)"#
        if let token = captures(create, in: command)?.first {
            guard let mask = fileMask(token), validMask(mask), explicitFileType(mask, in: token) else { return .invalidZIP }
            return .packMask(mask, markMatches: true)
        }
        let patterns = [
            (#"\#(zipVerb) +\#(scope)\#(group)\#(suffix)"#, false),
            (#"alle +\#(group)\#(suffix) +(?:verpacken|packen|zippen|komprimieren)"#, false),
            (#"markiere +\#(scope)\#(group) +und +(?:dann +)?\#(zipVerb) +(?:sie|diese|diese dateien)\#(suffix)"#, true),
            (#"(?:select|mark) +\#(scope)\#(group) +and +(?:then +)?\#(zipVerb) +them\#(suffix)"#, true)
        ]
        for (pattern, mark) in patterns {
            guard let token = captures(pattern, in: command)?.first, let mask = fileMask(token) else { continue }
            let vague = ["all", "alle", "alles", "dateien", "files", "ordner", "folders", "selection", "auswahl",
                         "them", "sie", "selected", "marked", "markierten", "ausgewählten"]
            guard validMask(mask), !vague.contains(token.lowercased()) else { return .invalidZIP }
            return .packMask(mask, markMatches: mark)
        }
        return .invalidZIP
    }

    /// Only these local requests may use the blue cursor. Explicit selection
    /// commands and the model's copy action continue to require actual marks.
    private static func currentCopy(_ input: String, to target: PanelSide?) -> CopilotRequest? {
        if ["copy", "kopieren", "kopiere", "kopier"].contains(input.lowercased()) {
            return .copyCurrent(singleFile: false, to: target)
        }
        let file = #"(?:(?:die|diese) +)?(?:(?:aktive|aktuelle|markierte|ausgewählte) +)?datei"#
        let english = #"copy +(?:(?:the|this) +)?(?:(?:active|current|highlighted|marked|selected) +)?file"#
        guard captures(#"kopiere? +\#(file)|\#(file) +kopieren|\#(english)"#, in: input) != nil else { return nil }
        return .copyCurrent(singleFile: true, to: target)
    }

    private static func maskCopy(_ command: String) -> CopilotRequest? {
        var input = command
        var target: PanelSide?
        for suffix in [" auf die andere seite", " to the other side"] where input.lowercased().hasSuffix(suffix) {
            input.removeLast(suffix.count)
            break
        }
        let directions = [(" nach links", PanelSide.left), (" nach rechts", .right),
                          (" to the left", .left), (" to the right", .right), (" to left", .left), (" to right", .right)]
        for (suffix, side) in directions where input.lowercased().hasSuffix(suffix) {
            target = side
            input.removeLast(suffix.count)
            break
        }
        if let request = currentCopy(input, to: target) { return request }
        if let action = [CopilotAction.copy, .move].first(where: { phrases[$0]?.contains(input.lowercased()) == true }) {
            return target.map { .selectionTransfer(action, to: $0) } ?? .action(action)
        }
        // A single mask and one destination. Do not split arbitrary commands
        // on "and" or allow a model to supply a second operation.
        let combined = [
            #"markiere +(?:alle +)?(.+?) +und +(?:dann +)?kopiere? +(?:sie|diese|diese dateien)"#,
            #"alle +(.+?) +markieren +und +kopieren"#,
            #"(?:select|mark) +(?:all +)?(.+?) +and +(?:then +)?copy +them"#,
            #"(?:select|mark) +and +copy +all +(.+)"#
        ]
        for pattern in combined {
            if let token = captures(pattern, in: input)?.first, let mask = fileMask(token) {
                return .copyMask(mask, to: target, markMatches: true)
            }
        }
        let patterns = [#"alle (.+?) kopieren"#, #"kopiere alle (.+)"#, #"copy all (.+)"#, #"(?:kopiere|copy) ([*.?].+)"#]
        for pattern in patterns {
            if let token = captures(pattern, in: input)?.first, let mask = fileMask(token) {
                return .copyMask(mask, to: target)
            }
        }
        return nil
    }

    /// Only filename masks are accepted from the model. The same restriction applies to local masks.
    static func validMask(_ mask: String) -> Bool {
        guard !mask.isEmpty, mask.utf8.count <= 255, mask != ".", mask != ".." else { return false }
        return mask.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "._-*?".unicodeScalars.contains($0)
        }
    }

    private static func fileMask(_ token: String) -> String? {
        var value = token
        for suffix in ["-dateien", " dateien", " files"] where value.lowercased().hasSuffix(suffix) {
            value.removeLast(suffix.count)
        }
        // Keep explicit extensions like *.die, but never infer one from an article.
        let references = ["die", "diese", "the", "these", "those", "selected", "marked", "markierten",
                          "ausgewählten", "gefundenen", "matching", "found", "visible", "sichtbaren"]
        guard !references.contains(value.lowercased()) else { return nil }
        guard validMask(value) else { return nil }
        if value.contains("*") || value.contains("?") { return value }
        if value.hasPrefix(".") { value.removeFirst() }
        if ["pdfs", "pngs", "jpgs", "jpegs", "gifs", "zips"].contains(value.lowercased()) { value.removeLast() }
        guard !value.isEmpty, value.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return "*." + value
    }

    private static func component(_ token: String) -> String? {
        var value = token
        if (value.first == "\"" && value.last == "\"") || (value.first == "„" && value.last == "“") {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 255,
              value == value.trimmingCharacters(in: .whitespaces),
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?;\"„“").union(.controlCharacters)) == nil
        else { return nil }
        return value
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { (text as NSString).substring(with: match.range(at: $0)) }
    }
}

/// A ZIP accepts only a validated literal from a local filename search.
/// A substring remains a single phrase, never a glob or a content query.
struct CopilotZIPSearch: Equatable {
    let term: String
    let exact: Bool

    init?(_ request: CopilotRequest) {
        switch request {
        case .searchSuggestion(let action, let name, .partialName) where action.isFilenameSearch:
            term = name
            exact = false
        case .action(let action, let name) where action.isFilenameSearch:
            term = name
            exact = true
        default: return nil
        }
        guard CopilotFilenameSearch(term, suggestion: exact ? .exactName : .partialName) != nil else { return nil }
    }

    func matches(_ item: FileItem) -> Bool {
        guard item.kind == .regularFile else { return false }
        return exact ? item.name.caseInsensitiveCompare(term) == .orderedSame
            : item.name.range(of: term, options: .caseInsensitive) != nil
    }

    func detail(count: Int) -> String {
        exact ? String(localized: "Visible files · \(count) named “\(term)”")
            : String(localized: "Visible files · \(count) with “\(term)” in the name")
    }
}

/// Compare complete names or stems without guessing substrings. Digit runs are
/// strings, so very long numbers do not overflow and "6" never matches "60".
struct CopilotFileName {
    private let parts: [String]
    private let includesExtension: Bool

    init(_ value: String) {
        parts = Self.tokens(value)
        includesExtension = !(value as NSString).pathExtension.isEmpty
    }

    func matches(_ name: String) -> Bool {
        guard !parts.isEmpty else { return false }
        let candidate = includesExtension ? name : (name as NSString).deletingPathExtension
        return Self.tokens(candidate) == parts
    }

    private static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var numeric = false
        func finish() {
            guard !current.isEmpty else { return }
            if numeric {
                let digits = current.drop(while: { $0 == "0" })
                result.append(digits.isEmpty ? "0" : String(digits))
            } else {
                result.append(current)
            }
            current = ""
        }
        for char in text.lowercased() {
            if char.isWhitespace || char == "-" || char == "_" {
                finish()
                continue
            }
            if numeric != char.isNumber { finish() }
            numeric = char.isNumber
            current.append(char)
        }
        finish()
        return result
    }
}

/// A model can supply a literal file name or a single extension, never a
/// panel query. In particular "text:" would read contents even in name mode.
struct CopilotFilenameSearch {
    let query: String
    let suggestion: CopilotSearchMode?

    init?(_ term: String, suggestion: CopilotSearchMode? = nil) {
        guard !term.isEmpty, term.utf8.count <= 255 else { return nil }
        self.suggestion = suggestion
        if term.hasPrefix("*.") {
            let ext = term.dropFirst(2)
            guard suggestion == nil, !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            query = "\(term) kind:file"
        } else {
            guard term != ".", term != "..", !term.hasSuffix("."),
                  term == term.trimmingCharacters(in: .whitespacesAndNewlines),
                  term.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0)
                      || " ._()-+".unicodeScalars.contains($0) }) else { return nil }
            let literal = term.contains(" ") ? "\"\(term)\"" : term
            // Content mode turns plain words into one text phrase in the panel.
            let prefix = suggestion == nil || suggestion == .exactName ? "name:" : ""
            query = "\(prefix)\(literal) kind:file"
        }
    }
}
