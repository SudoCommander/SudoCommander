import Foundation

extension CopilotParser {
    /// Match the whole follow-up before the general “then + verb” planning rule.
    /// A target typed by the user or a second verb must never reuse an old name.
    static func usesSuggestedFilename(_ text: String) -> Bool {
        guard text.utf8.count <= 512 else { return false }
        let input = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let file = #"(?:(?:die |diese )?(?:(?:markierte|ausgewählte|aktive|aktuelle) )?datei|sie|die kopie|das archiv)"#
        let german = #"(?:(?:dann |jetzt )?(?:benenne? (?:bitte )?\#(file) (?:bitte )?(?:wie vorgeschlagen |so )?um|\#(file) umbenennen)"#
            + #"|(?:kannst|könntest) du (?:bitte )?\#(file) umbenennen)"#
        let english = #"(?:(?:then |now |can you |could you )?(?:please )?rename (?:it|(?:the |this )?"#
            + #"(?:(?:marked|selected|current|active) )?file|the copy|the archive)(?: as suggested| to that name)?)"#
        return input.range(of: #"^(?:bitte |please )?(?:\#(german)|\#(english))[.!?]?$"#, options: .regularExpression) != nil
    }
}

/// A plain answer may supply a single literal basename. Only the local panel
/// determines the source. Never feed an answer back into the command parser.
struct CopilotFilename {
    let source: FileItem
    let tab: FilePanelTab.ID
    let target: String
    private(set) var previous: CopilotFileResult?
    var detail: String { "\(source.name) → \(target)" }

    func displayAnswer(_ answer: String) -> String {
        [source.name, target].reduce(answer) { text, name in
            text.replacingOccurrences(of: "`\(name)`", with: name)
                .replacingOccurrences(of: "**\(name)**", with: name)
        }
    }

    static var missingName: String {
        String(localized: "Which new name should I use? Ask for one filename with the same extension.")
    }

    static var missingFile: String {
        String(localized: "Which file should I rename? Mark one file or place the cursor on it.")
    }

    /// An existing archive can be selected manually. Only a completed
    /// copy operation, however, can establish which file is "the copy".
    func matchesReference(in text: String) -> Bool {
        switch CopilotFileResult.reference(in: text) {
        case .copy: return previous?.action == .copy
        case .packZip: return ArchiveService.isSupported(source.url)
        default: return true
        }
    }

    /// Keep a quoted name intact, including spaces. Never salvage the last
    /// component of a path or pick the first of several alternatives.
    private static func names(in text: String, suggestion: Bool = false) -> Set<String>? {
        let quoted = #"`[^`\n]+`|“[^”\n]+”|„[^“\n]+“|"[^"\n]+"|«[^»\n]+»|\*\*[^*\n]+\*\*"#
        let plain = #"(?<![^\s(,;])[^\s`“”„"«»*(),;]+\.[\p{L}\p{N}]+(?=[\s.,!?;:)]|$)"#
        guard let regex = try? NSRegularExpression(pattern: "(?:\(quoted))|(?:\(plain))") else { return nil }
        var names = Set<String>()
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { return nil }
            var part = text[range]
            guard part.contains(".") else { continue }
            if suggestion {
                let before = text[..<range.lowerBound]
                let after = text[range.upperBound...]
                if let last = before.last, !last.isWhitespace, !"(:,;→".contains(last) { return nil }
                if let next = after.first, !next.isWhitespace, !".,;:!?)".contains(next) { return nil }
                if !"`“„\"«*".contains(part.first ?? " "), !clearStart(before) { return nil }
            }
            if part.hasPrefix("**") { part = part.dropFirst(2).dropLast(2) }
            if let first = part.first, "`“„\"«".contains(first) { part = part.dropFirst().dropLast() }
            let name = String(part)
            guard CopilotParser.validFolderName(name), !name.contains("`") else { return nil }
            names.insert(name)
        }
        return names
    }

    /// With unquoted prose, an arbitrary last word could be only part of
    /// “Selected HTML Files.zip”. Require an identifiable start of the name.
    private static func clearStart(_ prefix: Substring) -> Bool {
        let lead = prefix.trimmingCharacters(in: .whitespaces)
        if lead.isEmpty || lead.last?.isNewline == true || lead.last.map({ ":→(".contains($0) }) == true { return true }
        let cue = #"(?i)\b(?:für|for|als|as|wäre|ist|empfehle|vorschlag|vorschlagen|nenne|nennen|schlage ich"#
            + #"|würde ich|ich würde|in|mit|suggest|recommend|try|name it|call it|how about|would be|to|is)$"#
        return lead.range(of: cue, options: .regularExpression) != nil
    }

    @MainActor static func selected(in panel: PanelViewModel) -> FileItem? {
        guard panel.selection.count <= 1, let id = panel.selection.first ?? panel.cursorID,
              let item = panel.items.first(where: { $0.id == id }), item.kind == .regularFile,
              !item.isRecursiveSearchResult, item.listedInode != nil else { return nil }
        return item
    }

    @MainActor init?(question: String, answer: String, panel: PanelViewModel, peer: PanelViewModel? = nil,
                     previous: CopilotFileResult? = nil) {
        let intent = #"(?i)\b(?:dateinam\w*|namensvorschlag|namen?|benenn\w*|nennen|nenne|umbenenn\w*"#
            + #"|schlage\s+.+?\s+vor|file ?name|call|rename|suggest\w*)\b"#
        guard (question + "\n" + answer).range(of: intent, options: .regularExpression) != nil || answer.contains("→"),
              let mentioned = Self.names(in: question), var proposed = Self.names(in: answer, suggestion: true) else { return nil }
        // A named original can be marked after the reply. Never pick an
        // alternative proposal just because another row is now selected.
        var owner = panel
        let item: FileItem?
        let reference = CopilotFileResult.reference(in: question)
        if let reference, reference == .copy || previous?.action == reference {
            guard let previous, previous.action == reference, let peer,
                  mentioned.isEmpty || mentioned == [previous.url.lastPathComponent] else { return nil }
            owner = previous.matches(CopilotContext.Panel(panel)) ? panel : peer
            guard previous.matches(CopilotContext.Panel(owner)) else { return nil }
            item = owner.items.first(where: previous.isOutput)
            self.previous = previous
        } else if mentioned.count == 1, let original = mentioned.first {
            if let peer, !panel.items.contains(where: { $0.name == original }) { owner = peer }
            let matches = owner.items.filter { $0.name == original && $0.kind == .regularFile && !$0.isRecursiveSearchResult }
            guard matches.count == 1 else { return nil }
            item = matches.first
        } else {
            guard mentioned.isEmpty else { return nil }
            item = Self.selected(in: panel)
        }
        guard let item, item.listedInode != nil else { return nil }
        proposed.remove(item.name)
        guard proposed.count == 1, let name = proposed.first else { return nil }
        let ext = FileOperationService.stemAndExtension(of: item.name).ext
        guard !ext.isEmpty, FileOperationService.stemAndExtension(of: name).ext == ext else { return nil }
        source = item
        tab = owner.activeTabID
        target = name
        guard matchesReference(in: question) else { return nil }
    }

    init(source: FileItem, tab: FilePanelTab.ID, target: String) {
        self.source = source
        self.tab = tab
        self.target = target
    }

    struct Offer {
        let name: CopilotFilename
        let request: CopilotRenameRequest
        var id: UUID { request.id }

        @MainActor func isCurrent(in app: AppViewModel) -> Bool {
            !app.commandsBlockedBySheet && !app.isFileOperationActive && !app.isDeepCompareActive &&
                app.onboardingStepIndex == nil && request.preview.context.matches(CopilotActions.context(app))
        }

        @MainActor func run(in app: AppViewModel, finished: @escaping (String, URL?) -> Void) {
            guard isCurrent(in: app) else { return }
            let folder = request.folder
            let target = folder.appendingPathComponent(name.target, isDirectory: false)
            var succeeded = false
            app.runAsyncOperation(kind: .rename, destinationName: nil, operation: { progress in
                try await request.runSingle(name.target, progress: progress)
            }, successMessage: { _ in
                succeeded = true
                return String(localized: "Renamed: \(name.target)")
            }, completion: { [weak app] in
                guard let app else { return }
                finished(app.statusMessage, succeeded ? target : nil)
                app.reloadPanels(showing: folder, focusURL: succeeded ? target : nil)
            })
        }
    }

    @MainActor func prepare(in app: AppViewModel) async throws -> Offer {
        if let previous {
            let source: CopilotFileIntent.Source = previous.action == .copy ? .result : .archive
            let intent = CopilotFileIntent(kind: .rename, source: source, name: target)
            let result = await CopilotActions.resolve(.file(intent, previous: previous), in: app, direct: false)
            if case .blocked(let message) = result { throw FileOperationError(message: message) }
            guard case .ready(let preview) = result, let offer = preview.literalRename else { throw CopilotFailure.stale }
            return Offer(name: self, request: offer.request)
        }
        guard app.activePanel.activeTabID == tab else {
            throw FileOperationError(message: String(localized: "Select “\(source.name)” in the other panel to review the rename."))
        }
        guard let item = Self.selected(in: app.activePanel) else { throw FileOperationError(message: Self.missingFile) }
        guard item == source else {
            throw FileOperationError(message: String(localized: "This name was suggested for “\(source.name)”. Select that file."))
        }
        let request = try await CopilotActions.singleRename(item, in: app)
        try await request.validateSingle(target)
        return Offer(name: self, request: request)
    }
}
