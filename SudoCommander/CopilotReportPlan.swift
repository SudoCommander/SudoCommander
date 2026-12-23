import Foundation

/// This projection keeps the report and cited locations. It deliberately
/// cannot provide the underlying excerpts to any of the export formats.
struct CopilotReportRow {
    struct Citation {
        let id: Int
        let fileID: Int
        let name: String
        let location: String
    }

    let finding: CopilotFinding
    let citations: [Citation]

    static func resolve(_ report: CopilotDocumentReport) throws -> [Self] {
        var index: [Int: Citation] = [:]
        var names: [Int: String] = [:]
        let limits = 1...CopilotDocumentProtocol.passageLimit
        guard limits.contains(report.findings.count), limits.contains(report.sources.count) else { throw ReportError.evidence }
        for source in report.sources {
            guard source.id > 0, source.fileID > 0, index[source.id] == nil, validLocation(source.location) else {
                throw ReportError.evidence
            }
            if let name = names[source.fileID] {
                guard name == source.name else { throw ReportError.evidence }
            } else {
                guard CopilotInventoryScanner.allowedName(source.name) else { throw ReportError.evidence }
                names[source.fileID] = source.name
            }
            index[source.id] = Citation(id: source.id, fileID: source.fileID, name: source.name, location: source.location)
        }
        return try report.findings.map { finding in
            let ids = finding.sourceIDs
            guard limits.contains(ids.count), Set(ids).count == ids.count else { throw ReportError.evidence }
            let citations = try ids.map { id in
                guard let citation = index[id] else { throw ReportError.evidence }
                return citation
            }
            return CopilotReportRow(finding: finding, citations: citations)
        }
    }

    private static func validLocation(_ location: String) -> Bool {
        guard !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              location.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return location.components(separatedBy: " · ").allSatisfy {
            let label = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return !label.hasPrefix("/") && !label.hasPrefix("file:") && !label.hasPrefix("~/")
        }
    }
}

private enum ReportError: LocalizedError {
    case evidence, ambiguous

    var errorDescription: String? {
        switch self {
        case .evidence:
            return String(localized: "The report contains an invalid source reference.")
        case .ambiguous:
            return String(localized: "Each file needs one clear assignment and a valid new name.")
        }
    }
}

/// Only the local inventory maps a cited file ID to a URL. An analysis
/// approval is never an approval to rename or move a document.
enum CopilotReportPlan {
    private struct Assignment {
        let title: String
        let files: [CopilotReportRow.Citation]
    }

    static func canRename(_ report: CopilotDocumentReport) -> Bool {
        (try? assignments(report, renaming: true)) != nil
    }

    static func canSort(_ report: CopilotDocumentReport) -> Bool {
        (try? assignments(report, renaming: false)) != nil
    }

    static func rename(_ report: CopilotDocumentReport, in inventory: CopilotInventory) async throws -> CopilotChangePlan {
        try await prepare(report, in: inventory, renaming: true)
    }

    static func sort(_ report: CopilotDocumentReport, in inventory: CopilotInventory) async throws -> CopilotChangePlan {
        try await prepare(report, in: inventory, renaming: false)
    }

    /// Multiple references to the same file within one finding are fine.
    /// One finding about several files can group them but cannot rename them.
    private static func assignments(_ report: CopilotDocumentReport, renaming: Bool) throws -> [Assignment] {
        var assigned = Set<Int>()
        return try CopilotReportRow.resolve(report).map { row in
            let title = row.finding.title
            guard CopilotInventoryScanner.allowedName(title) else { throw ReportError.ambiguous }
            var files: [CopilotReportRow.Citation] = []
            for citation in row.citations where !files.contains(where: { $0.fileID == citation.fileID }) {
                guard assigned.insert(citation.fileID).inserted else { throw ReportError.ambiguous }
                files.append(citation)
            }
            if renaming {
                guard files.count == 1, let file = files.first else { throw ReportError.ambiguous }
                _ = try newName(title, for: file.name)
            }
            return Assignment(title: title, files: files)
        }
    }

    private static func newName(_ title: String, for original: String) throws -> String {
        let ext = FileOperationService.stemAndExtension(of: original).ext
        var name = title
        if !ext.isEmpty {
            let suffix = "." + ext
            if title.lowercased().hasSuffix(suffix.lowercased()) { name.removeLast(suffix.count) }
            name += suffix
        }
        guard name != original, CopilotInventoryScanner.allowedName(name),
              FileOperationService.stemAndExtension(of: name).ext == ext else { throw ReportError.ambiguous }
        return name
    }

    private static func prepare(_ report: CopilotDocumentReport, in inventory: CopilotInventory,
                                renaming: Bool) async throws -> CopilotChangePlan {
        try Task.checkCancellation()
        var steps: [CopilotPlanStep] = []
        for assignment in try assignments(report, renaming: renaming) {
            let entries = try assignment.files.map { source in
                guard let entry = inventory.entries.first(where: { $0.id == source.fileID }),
                      !entry.isDirectory, entry.url.lastPathComponent == source.name else { throw ReportError.evidence }
                return entry
            }
            if renaming, let entry = entries.first {
                let name = try newName(assignment.title, for: entry.url.lastPathComponent)
                steps.append(.init(kind: .rename, ids: [entry.id], isTarget: false, folder: "", name: name))
                continue
            }
            for side in [false, true] {
                let ids = entries.filter { $0.isTarget == side }.map(\.id)
                guard !ids.isEmpty else { continue }
                steps.append(.init(kind: .createFolder, ids: [], isTarget: side, folder: "", name: assignment.title))
                steps.append(.init(kind: .move, ids: ids, isTarget: side, folder: assignment.title, name: ""))
            }
        }
        return try await CopilotPlanEngine.prepare(steps, in: inventory)
    }
}
