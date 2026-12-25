import Foundation

struct CopilotPassage: Equatable, Sendable {
    let location: String
    let text: String
}

struct CopilotReadResult: Equatable, Sendable {
    let passages: [CopilotPassage]
    let warnings: [String]
    let skippedPagesWithoutOCR: Bool
}

/// File IDs bind to the local inventory. A displayed reference can also
/// include the file number to distinguish documents with the same name.
/// A report keeps the exact text submitted, even after a later edit.
struct CopilotDocumentSource: Identifiable, Equatable, Sendable {
    let id: Int
    let fileID: Int
    let name: String
    let location: String
    let text: String

    var characterCount: Int { name.utf16.count + location.utf16.count + text.utf16.count }

    func replacingText(_ value: String) -> Self {
        Self(id: id, fileID: fileID, name: name, location: location, text: value)
    }
}

struct CopilotFinding: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
    let summary: String
    let audience: String
    let objectives: String
    let sourceIDs: [Int]
}

struct CopilotDocumentReport: Identifiable, Equatable, Sendable {
    let id = UUID()
    let question: String
    let sources: [CopilotDocumentSource]
    let findings: [CopilotFinding]
}

enum CopilotReportFormat: String, CaseIterable {
    case docx, xlsx, markdown = "md"
}

/// Capture the user's exact approval before any asynchronous work.
struct CopilotDocumentRequest: Equatable {
    let question: String
    let sources: [CopilotDocumentSource]
    let followUp: Bool
    let recipient: CopilotAnalysisRecipient
    let german: Bool
}

enum CopilotDocumentError: LocalizedError {
    case limits, unverified, incomplete, approval, badName, noContent

    var errorDescription: String? {
        switch self {
        case .limits:
            let excerpts = CopilotDocumentProtocol.passageLimit.formatted(.number)
            let characters = CopilotDocumentProtocol.characterLimit.formatted(.number)
            return String(localized: "Choose up to \(excerpts) excerpts and \(characters) characters, including names and references.")
        case .unverified:
            return String(localized: "The answer did not provide valid references to the approved excerpts.")
        case .incomplete:
            return String(localized: "The report did not cite every submitted document. Try a smaller selection.")
        case .approval:
            return String(localized: "The selection or connection changed. Review the excerpts again.")
        case .badName:
            return String(localized: "Choose a new report name without a path. Existing files are kept.")
        case .noContent:
            return String(localized: "No usable excerpts were found in the selected documents.")
        }
    }
}
