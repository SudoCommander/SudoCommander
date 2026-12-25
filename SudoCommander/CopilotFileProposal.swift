import Foundation

/// A model describes one operation without paths, executable text, approval
/// flags, row IDs or a filename invented in a prior turn.
extension CopilotFileIntent {
    static let instructions = """
    SudoCommander has two panels. Use action "file" for one file, a counted selection or switching panels.
    "The file" means current: use the one orange mark, otherwise the blue cursor. No Space needed for one file.
    Space marks multiple items. Do not ask for a list or the current filename. The app resolves these references locally.
    F2 renames in place, F3 views, F4 edits text, F5 copies, F6 moves, F7 creates a folder (newFolder), Tab switches panels.
    Copy or move to the opposite panel by default. Copy and rename the copy is ONE copy with name. The original stays.
    For action "file", message is empty and argument is an object with exactly six strings:
    kind = copy, move, rename, view, edit or switchPanel.
    role = current, named, marked, copy (the last copy), archive (the last created ZIP), or result (last output).
    source = exact filename from the latest request for named, otherwise "". Do not infer a name from earlier messages.
    side = left or right only for an explicit destination panel, otherwise "".
    name = exact new filename in the latest request for copy, move or rename, otherwise "". Preserve spelling.
    count = requested number of marked files as digits for marked, otherwise "".
    Example: {"action":"file",
    "argument":{"kind":"copy","role":"current","source":"","side":"right","name":"Report.txt","count":""},"message":""}
    Use the ordinary copy and move actions for a marked selection and packZip for marked entries. multiRename opens a preview.
    Never invent a file or a selection. The Mac validates the proposal and waits for a separate, explicit user click.
    """

    static var argumentSchema: [String: Any] {
        let properties: [String: Any] = [
            "kind": ["type": "string", "enum": Kind.allCases.map(\.rawValue)] as [String: Any],
            "role": ["type": "string", "enum": ["current", "named", "marked", "copy", "archive", "result"]] as [String: Any],
            "side": ["type": "string", "enum": ["", "left", "right"]] as [String: Any],
            "source": ["type": "string"], "name": ["type": "string"], "count": ["type": "string"]
        ]
        let operation: [String: Any] = [
            "type": "object", "properties": properties, "required": properties.keys.sorted(), "additionalProperties": false
        ]
        return ["anyOf": [["type": "string"], operation]]
    }

    /// Check whole literal boundaries. A filename at the end of a path or a
    /// substring of another filename is never an independent argument.
    private static func supplied(_ name: String, in text: String) -> Bool {
        guard CopilotParser.validFolderName(name), !name.contains("\u{60}") else { return false }
        // Consume a quoted name as one token, including when it follows
        // a path separator. Never retry a match inside that token.
        let literal = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?:\#(quotedNamePattern))|(\#(literal))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        for token in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(token.range, in: text) else { return false }
            if token.range(at: 1).location == NSNotFound, text[range].dropFirst().dropLast() != name { continue }
            if let before = text[..<range.lowerBound].last, !before.isWhitespace, before != "(" { continue }
            let rest = text[range.upperBound...]
            if let after = rest.first, !after.isWhitespace, !",)".contains(after),
               !(rest.count == 1 && ".!?".contains(after)) { continue }
            return true
        }
        return false
    }

    init(proposal fields: [String: String], question: String) throws {
        guard fields.count == 6, let raw = fields["kind"], let kind = Kind(rawValue: raw),
              let role = fields["role"], let original = fields["source"], let name = fields["name"],
              let side = fields["side"], let count = fields["count"],
              (role == "named") == !original.isEmpty,
              original.isEmpty || Self.supplied(original, in: question),
              name.isEmpty || Self.supplied(name, in: question),
              side.isEmpty || PanelSide(rawValue: side) != nil,
              role == "marked" || count.isEmpty else { throw CopilotServiceError.invalid }
        let source: Source
        switch role {
        case "current": source = .current
        case "named": source = .named(original)
        case "copy": source = .result
        case "archive": source = .archive
        case "result": source = .last
        case "marked":
            if count.isEmpty { source = .marked(nil) } else {
                guard let number = Int(count), number > 0, String(number) == count else { throw CopilotServiceError.invalid }
                source = .marked(number)
            }
        default: throw CopilotServiceError.invalid
        }
        let transfer = kind == .copy || kind == .move
        guard transfer || side.isEmpty || kind == .switchPanel,
              transfer || name.isEmpty || kind == .rename,
              kind != .rename || !name.isEmpty,
              kind != .switchPanel || source == .current,
              role != "marked" || (transfer && name.isEmpty) else { throw CopilotServiceError.invalid }
        self.init(kind: kind, source: source, side: PanelSide(rawValue: side), name: name.isEmpty ? nil : name)
    }
}
