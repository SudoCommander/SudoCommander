import Foundation

extension CopilotFileIntent {
    // Apostrophes within words such as “I'd” do not start a filename.
    static let quotedNamePattern = #""[^"]+"|„[^“]+“|“[^”]+”|«[^»]+»|»[^«]+«|‘[^’]+’|`[^`]+`|(?<![\p{L}\p{N}])'[^']+'"#

    /// Parse one whole local instruction. A transfer with a new name is one
    /// operation. No other sequence of commands is accepted here.
    static func parse(_ text: String) -> Self? {
        guard let command = FileLanguage.command(text) else { return nil }
        return FileLanguage.panel(command) ?? FileLanguage.rename(command)
            ?? FileLanguage.transfer(command) ?? FileLanguage.openFile(command)
    }
}

private enum FileLanguage {
    typealias Intent = CopilotFileIntent

    /// Anchor both ends and retain the original spelling of file names.
    private static func parts(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z", options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: text) else { return "" }
            return String(text[range])
        }
    }

    static func command(_ text: String) -> String? {
        guard text.utf8.count <= 1024 else { return nil }
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = #"^(?:(?:dann|jetzt|nun|then|now) +)?(?:(?:bitte|please),? +)?"#
        body = body.replacingOccurrences(of: prefix, with: "", options: [.regularExpression, .caseInsensitive])
        let polite = #"^(?:kannst du|könntest du|würdest du|can you|could you|would you) +(?:(?:bitte|please) +)?"#
        if let range = body.range(of: polite, options: [.regularExpression, .caseInsensitive]) {
            body.removeSubrange(range)
            if body.last == "?" { body.removeLast() }
        }
        if body.last == "." || body.last == "!" { body.removeLast() }
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/\\:*?;<>|"))
        guard !body.isEmpty, body.rangeOfCharacter(from: forbidden) == nil,
              !body.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else { return nil }
        return body
    }

    private static let delimiters: [Character: Character] = [
        "\"": "\"", "„": "“", "“": "”", "«": "»", "»": "«", "‘": "’", "`": "`", "'": "'"
    ]
    // “in” and “as” inside a quoted source never separate two arguments.
    private static let subject = #"((?:\#(Intent.quotedNamePattern)|[^"„“”«»‘’`'])+?)"#

    /// Quoting makes words such as “and” literal. For unquoted multi-word
    /// names insist on an extension and reject possible directions or verbs.
    private static func literal(_ text: String, requireExtension: Bool = false) -> String? {
        if let first = text.first, let end = delimiters[first] {
            guard text.count >= 3, text.last == end else { return nil }
            let name = String(text.dropFirst().dropLast())
            guard !name.contains(first), !name.contains(end), CopilotParser.validFolderName(name) else { return nil }
            if requireExtension && !name.contains(".") { return nil }
            return name
        }
        let reserved = #"(?i)(?:^| )(?:und|oder|dann|nicht|nie|kein\w*|nur|außer|ohne|statt|wenn|nach|als|in|zu|von|unter|mit|auf|um"#
            + #"|and|or|then|not|never|no|except|unless|instead|if|to|into|from|as|with|without|only|all|alle|bitte|please"#
            + #"|ordner|folder|verzeichnis|directory|panel|pane|file|datei|dateien|files|auswahl|selection|copies|kopien"#
            + #"|kopier\w*|verschieb\w*|lösch\w*|benenn\w*|umbenenn\w*|copy|move|delete|rename|search|edit|show|view)(?: |$)"#
        guard CopilotParser.validFolderName(text),
              parts(#"(?:[\p{L}\p{M}\p{N}_+-]+ )*[\p{L}\p{M}\p{N}_+.-]+"#, text) != nil,
              text.range(of: reserved, options: .regularExpression) == nil else { return nil }
        if requireExtension || text.contains(" ") {
            guard text.range(of: #"\.[\p{L}\p{N}]+$"#, options: .regularExpression) != nil else { return nil }
        }
        return text
    }

    private static let germanFile = #"(?:(?:die|diese) +)?(?:(?:aktive|aktuelle|markierte|ausgewählte) +)?datei"#
    private static let englishFile = #"(?:(?:the|this) +)?(?:(?:active|current|selected|marked|highlighted) +)?file"#
    private static let result = #"(?:(?:die|diese) +)?(?:kopie|kopierte datei)|(?:(?:the|this) +)?(?:copy|copied file)"#

    private static func single(_ text: String) -> Intent.Source? {
        if parts(#"\#(germanFile)|\#(englishFile)|sie|it"#, text) != nil { return .current }
        if parts(result, text) != nil { return .result }
        if parts(#"(?:das |the )?(?:erstellte |created )?(?:zip[- ]?)?(?:archiv|archive)"#, text) != nil { return .archive }
        if parts(#"(?:das |the )?(?:letzte ergebnis|last result)"#, text) != nil { return .last }
        let named = #"(?:(?:die +)?datei +(?:namens +)?|(?:the +)?file +(?:named +)?)(.+)"#
        if let token = parts(named, text)?.first { return literal(token).map(Intent.Source.named) }
        return literal(text, requireExtension: true).map(Intent.Source.named)
    }

    private static let numbers = [
        "zwei": 2, "beide": 2, "beiden": 2, "drei": 3, "vier": 4, "fünf": 5, "sechs": 6,
        "sieben": 7, "acht": 8, "neun": 9, "zehn": 10, "two": 2, "both": 2, "three": 3,
        "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10
    ]

    private static func marked(_ text: String) -> Intent.Source? {
        let count = #"(?:(?:die|diese|alle|the|these|all) +)?([\p{L}0-9]+) +"#
        let files = #"(?:(?:markierten|ausgewählten|marked|selected) +)?(?:dateien|files)"#
        guard let word = parts(count + files, text)?.first?.lowercased(),
              let value = numbers[word] ?? Int(word), value > 0 else { return nil }
        return .marked(value)
    }

    /// The side always describes the destination. An explicitly requested
    /// opposite panel needs no left/right assumption.
    private static let direction = #"(?:nach +(?:links|rechts)|(?:ins|in (?:den|das|die)|auf die|zum) +"#
        + #"(?:link|recht|ander|gegenüberliegend)(?:e|en) +(?:panel(?:[ -]?bereich)?|bereich|seite|fenster)"#
        + #"|(?:to|into|on) +(?:the +)?(?:(?:left|right)(?: +(?:panel|pane|side))?|(?:other|opposite) +(?:panel|pane|side)))"#

    private static func side(_ phrase: String) -> PanelSide? {
        if phrase.range(of: #"(?i)\b(?:link(?:s|e|en)|left)\b"#, options: .regularExpression) != nil { return .left }
        if phrase.range(of: #"(?i)\b(?:recht(?:s|e|en)|right)\b"#, options: .regularExpression) != nil { return .right }
        return nil
    }

    static func panel(_ command: String) -> Intent? {
        if parts(#"(?:das +)?panel wechseln|wechs(?:le|el) (?:das panel|die seite)|switch (?:panels|panes|sides)"#, command) != nil {
            return Intent(kind: .switchPanel)
        }
        let switchTo = #"(?:wechs(?:le|el)|springe?|switch) +(\#(direction))"#
        let switchAfter = #"(\#(direction)) +wechseln"#
        let activate = #"(?:aktiviere?|activate) +((?:(?:das|the) +)?(?:linke|rechte|left|right) +(?:panel|pane))"#
        let request = parts(switchTo, command) ?? parts(switchAfter, command) ?? parts(activate, command)
        guard let target = request?.first else { return nil }
        return Intent(kind: .switchPanel, side: side(target))
    }

    static func rename(_ command: String) -> Intent? {
        let target = #" +(?:in|auf|zu|als) +(.+)"#
        let patterns = [
            #"benenne? +(?:bitte +)?"# + subject + target + " +um",
            subject + target + " +umbenennen",
            "rename +" + subject + " +to +(.+)"
        ]
        for pattern in patterns {
            guard let pair = parts(pattern, command), let source = single(pair[0]), let name = literal(pair[1]) else { continue }
            return Intent(kind: .rename, source: source, name: name)
        }
        return nil
    }

    static func openFile(_ command: String) -> Intent? {
        let patterns: [(Intent.Kind, String)] = [
            (.view, #"zeige? +(?:mir +)?(.+?)(?: +an)?"#),
            (.view, #"(?:mir +)?(.+) +anzeigen"#),
            (.view, #"(?:view|show|preview) +(?:me +)?(.+)"#),
            (.edit, #"bearbeite? +(.+)"#), (.edit, #"(.+) +bearbeiten"#), (.edit, #"edit +(.+)"#),
            (.edit, #"öffne +(.+) +(?:im editor|zum bearbeiten)"#),
            (.edit, #"open +(.+) +(?:in the editor|for editing)"#)
        ]
        for (kind, pattern) in patterns {
            guard let text = parts(pattern, command)?.first, let source = single(text) else { continue }
            return Intent(kind: kind, source: source)
        }
        return nil
    }

    private static func transferBody(_ command: String) -> (Intent.Kind, String)? {
        if let match = parts(#"(kopiere?|copy|verschiebe?|move) +(?:bitte +)?(.+)"#, command) {
            let copy = ["kopiere", "kopier", "copy"].contains(match[0].lowercased())
            return (copy ? .copy : .move, match[1])
        }
        if let match = parts(#"(.+?) +(kopieren|verschieben)( +und +.+)?"#, command) {
            return (match[1].lowercased() == "kopieren" ? .copy : .move, match[0] + match[2])
        }
        return nil
    }

    private static func namedTransfer(_ body: String) -> [String]? {
        let join = subject + #",? +und +(?:dann +)?"#
        let referent = #"(?:sie|die datei|die kopie|die kopierte datei)(?: +dann)?"#
        let target = #" +(?:in|auf|zu) +(.+)"#
        let patterns = [
            join + #"benenne? +"# + referent + target + " +um",
            join + #"nenne? +"# + referent + " +(.+)",
            subject + #",? +and +(?:then +)?(?:name|call) +(?:it|the file|the copy) +(.+)"#,
            join + referent + target + " +umbenennen",
            subject + #",? +and +(?:then +)?rename +(?:it|the file|the copy) +to +(.+)"#,
            subject + #" +(?:als|unter dem namen|as|with the name) +(.+)"#
        ]
        for pattern in patterns {
            if let match = parts(pattern, body) { return match }
        }
        return nil
    }

    static func transfer(_ command: String) -> Intent? {
        guard let (kind, body) = transferBody(command) else { return nil }
        let trailing = parts(#"(.+?) +(\#(direction))"#, body)
        let argument = trailing?.first ?? body
        let pair = namedTransfer(argument)
        let leading = pair.flatMap { parts(#"(.+?) +(\#(direction))"#, $0[0]) }
        guard leading == nil || trailing == nil else { return nil }
        let sourceText = leading?.first ?? pair?.first ?? argument
        let destination = leading?.last ?? trailing?.last
        guard let source = single(sourceText) ?? marked(sourceText) else { return nil }
        let name = pair.flatMap { literal($0[1]) }
        if pair != nil {
            guard name != nil else { return nil }
            if case .marked = source { return nil }
        } else if kind == .copy, source == .current {
            // Keep the existing cursor-copy path and its early-submit behavior.
            let simple = #"nach (?:links|rechts)|auf die andere seite|to (?:the )?(?:left|right)|to the other side"#
            let pronoun = ["sie", "it"].contains(sourceText.lowercased())
            if !pronoun && (destination == nil || parts(simple, destination ?? "") != nil) { return nil }
        }
        return Intent(kind: kind, source: source, side: destination.flatMap(side), name: name)
    }
}
