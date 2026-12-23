import Foundation

/// Type-ahead: letters typed in quick succession form a prefix, and the cursor jumps to the first entry with that prefix.
///
/// Pure and unit-tested.
enum TypeAhead {
    /// Pause after which the next key starts a new prefix.
    static let timeout: TimeInterval = 1.0

    /// Returns the prefix after typing `char`: extends `buffer` within the timeout,
    /// otherwise starts over.
    ///
    /// - Parameters:
    ///   - buffer: The prefix typed so far.
    ///   - lastInput: The time of the previous keystroke.
    ///   - char: The newly typed character.
    ///   - now: The time of the current keystroke.
    static func nextBuffer(_ buffer: String, lastInput: Date, char: String, now: Date) -> String {
        now.timeIntervalSince(lastInput) <= timeout ? buffer + char : char
    }

    /// Finds the first entry (list order, ".." skipped) whose visible name starts with
    /// `prefix` — case- and diacritic-insensitive.
    ///
    /// - Returns: The ID of the matching entry, or `nil` if `prefix` is empty or nothing matches.
    static func match(in items: [FileItem], prefix: String) -> FileItem.ID? {
        guard !prefix.isEmpty else { return nil }
        return items.first { item in
            !item.isParentEntry
                && item.displayName.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }?.id
    }

    /// The character a marking key adds to a running prefix: + - * continue a
    /// name such as "link-to-…" that is being typed.
    ///
    /// At the start of a name and after the pause the key keeps its marking
    /// meaning; Space always marks, so "jump, then mark" keeps working.
    ///
    /// - Parameters:
    ///   - key: The key the event catcher recognized.
    ///   - buffer: The prefix typed so far (empty once another key ended it).
    ///   - lastInput: The time of the previous type-ahead keystroke.
    ///   - now: The time of the current keystroke.
    /// - Returns: "+", "-" or "*" to append, or `nil` when the key marks.
    static func continuation(for key: CommanderKey, buffer: String, lastInput: Date, now: Date) -> String? {
        guard !buffer.isEmpty, now.timeIntervalSince(lastInput) <= timeout else { return nil }
        switch key {
        case .markPattern: return "+"
        case .unmarkPattern: return "-"
        case .invertMarks: return "*"
        default: return nil
        }
    }

    /// Whether a typed character starts or extends a type-ahead prefix.
    ///
    /// Space and + - * keep their commander meaning; + - * only continue a running
    /// prefix (see ``continuation(for:buffer:lastInput:now:)``). Function and arrow keys
    /// (private-use characters) and control characters never qualify.
    static func accepts(_ text: String) -> Bool {
        guard text.count == 1, let scalar = text.unicodeScalars.first,
              !" +-*".contains(text) else { return false }
        if (0xF700...0xF8FF).contains(scalar.value) { return false }
        if CharacterSet.controlCharacters.contains(scalar) { return false }
        return CharacterSet.alphanumerics.contains(scalar)
            || CharacterSet.punctuationCharacters.contains(scalar)
            || CharacterSet.symbols.contains(scalar)
    }
}
