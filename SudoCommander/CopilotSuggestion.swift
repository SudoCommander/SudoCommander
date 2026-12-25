import Foundation

/// A model can offer a local search draft or a single catalog action. It
/// cannot inject a general command into the editor (especially in Direct mode).
struct CopilotSuggestion: Equatable {
    let command: String
    let request: CopilotRequest

    var requiresPanels: Bool { !request.canRefreshSearch }

    var label: String {
        if requiresPanels, case .action(let action, let argument) = request {
            if action == .copy { return String(localized: "Copy") }
            if action == .move { return String(localized: "Move") }
            return argument.isEmpty ? action.title : "\(action.title) — \(argument)"
        }
        return command
    }

    init?(_ command: String) {
        guard command.utf8.count <= 1024, command.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              command == command.trimmingCharacters(in: .whitespaces), var request = CopilotParser.parse(command) else { return nil }
        // A model's generic “Copy” still means marked items only.
        if case .copyCurrent(false, nil) = request { request = .action(.copy) }
        if !request.canRefreshSearch {
            guard case .action(let action, let argument) = request, !action.isFilenameSearch,
                  !command.contains("/"), !command.contains("\\"), !command.contains(".."),
                  CopilotClient.validProposal(action, argument: argument) else { return nil }
        }
        self.command = command
        self.request = request
    }

    /// Older providers may still answer "type “Find files containing …”".
    /// Recover only complete, quoted searches for a term the user actually supplied.
    /// Prose, examples with invented names and quoted file operations stay inert.
    static func quotedSearches(in text: String, question: String) -> [Self] {
        let pattern = #"“[^”\n]+”|„[^“\n]+“|"[^"\n]+"|`[^`\n]+`|«[^»\n]+»"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var offers: [Self] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(12) {
            guard let range = Range(match.range, in: text) else { continue }
            let raw = String(text[range].dropFirst().dropLast())
            guard let offer = Self(raw), !offer.requiresPanels,
                  !offers.contains(where: { $0.request == offer.request }) else { continue }
            let term: String
            switch offer.request {
            case .action(_, let value), .searchSuggestion(_, let value, _): term = value
            default: continue
            }
            guard question.localizedCaseInsensitiveContains(term) else { continue }
            offers.append(offer)
            if offers.count == 3 { break }
        }
        return offers
    }
}
