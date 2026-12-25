import AppKit
import Combine

/// Private to one sheet. Neither a persistent folder permission nor a
/// previously submitted report is authority to disclose any text.
@MainActor
final class CopilotDocuments: ObservableObject {
    weak var analysis: CopilotAnalysis?
    @Published private(set) var files: [CopilotInventoryEntry] = []
    @Published private(set) var oversizedCount = 0
    @Published private(set) var unsupportedCount = 0
    @Published private(set) var readCount = 0
    @Published var selectedFiles = Set<Int>() {
        didSet { if oldValue != selectedFiles { invalidateRead() } }
    }
    @Published var ocr = false {
        didSet { if oldValue != ocr { invalidateRead() } }
    }
    @Published private var skippedPagesWithoutOCR = false
    @Published private(set) var sources: [CopilotDocumentSource] = []
    @Published private(set) var warnings: [String] = []
    @Published private var edits: [Int: String] = [:]
    @Published var selectedSources = Set<Int>() {
        didSet { if oldValue != selectedSources { invalidateApproval() } }
    }
    @Published private(set) var reports: [CopilotDocumentReport] = []
    @Published private var reportIndex = 0 {
        didSet { if oldValue != reportIndex { invalidateApproval() } }
    }
    @Published private var approval: CopilotDocumentRequest?
    private var revision = UUID()
    private var originals: [Int: String] = [:]
    private var isFollowUp = false

    static func recognizes(_ input: String, command: CopilotRequest?) -> Bool {
        if let command, command != .invalid { return false }
        let text = input.lowercased()
        let subject = #"\b(dokument\w*|schulung\w*|kurs(?:e|en)?|unterlagen|präsentation\w*|pdfs?|docx|xlsx|pptx|"#
            + #"documents?|trainings?|courses?|slides?|handouts?)\b"#
        let intent = #"\b(fass\w*|zusammenfass\w*|analys\w*|analyz\w*|untersuche|lies|lese|inhalt\w*|worum|"#
            + #"beschreibe|lernziel\w*|"#
            + #"summari\w*|overview|read|describe|objectives?|contents?)\b"#
        return text.range(of: subject, options: .regularExpression) != nil
            && text.range(of: intent, options: .regularExpression) != nil
    }

    func reset() {
        clearExcerpts()
        files = []
        unsupportedCount = 0
        oversizedCount = 0
        selectedFiles = []
        ocr = false
        reports = []
        reportIndex = 0
    }

    private func clearExcerpts() {
        invalidateRead()
        selectedSources = []
        sources = []
        originals = [:]
        edits = [:]
        isFollowUp = false
    }

    private func invalidateRead() {
        invalidateApproval()
        readCount = 0
        warnings = []
        skippedPagesWithoutOCR = false
        if let analysis, analysis.stage == .files, !analysis.needsDocumentRefresh { analysis.notice = "" }
    }

    func prepare(_ inventory: CopilotInventory, preselect: Bool = true) {
        reset()
        let candidates = inventory.entries.filter { !$0.isDirectory }
        let supported = candidates.filter(CopilotDocumentReader.supports)
        files = supported.filter { $0.size >= 0 && $0.size <= 32 * 1_024 * 1_024 }
        unsupportedCount = candidates.count - supported.count
        oversizedCount = supported.count - files.count
        if preselect && files.count <= 16 { selectedFiles = Set(files.map(\.id)) }
    }

    var canRead: Bool {
        guard let analysis, analysis.stage == .files, !analysis.busy, !analysis.needsDocumentRefresh else { return false }
        return (1...16).contains(selectedFiles.count) && selectedFiles.isSubset(of: files.map(\.id))
    }

    var canRetryWithOCR: Bool { skippedPagesWithoutOCR && !ocr && canRead }
    var omittedScans: Bool { skippedPagesWithoutOCR && !ocr && !sources.isEmpty && !isFollowUp }

    func retryWithOCR() {
        guard canRetryWithOCR else { return }
        ocr = true
        read()
    }

    func read() {
        guard canRead, let analysis, let inventory = analysis.inventory else { return }
        let selected = files.filter { selectedFiles.contains($0.id) }
        let recognize = ocr
        invalidateRead()
        if analysis.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            analysis.question = String(localized: "Summarize each document separately and cite the relevant excerpts.")
        }
        let stamp = revision
        analysis.startDocumentRead(inventory) { [self] state in
            try Task.checkCancellation()
            guard stamp == revision else { throw CopilotDocumentError.approval }
            let result = try await collect(selected, recognize: recognize, stamp: stamp)
            try await state.finishDocumentRead(inventory)
            guard stamp == revision else { throw CopilotDocumentError.approval }
            warnings = result.notices
            skippedPagesWithoutOCR = result.skippedPagesWithoutOCR
            guard !result.passages.isEmpty else {
                if warnings.isEmpty { state.notice = CopilotDocumentError.noContent.localizedDescription }
                return
            }
            install(result.passages)
            state.stage = .excerpts
        }
    }

    private struct ReadSelection {
        var passages: [CopilotDocumentSource] = []
        var notices: [String] = []
        var skippedPagesWithoutOCR = false
    }

    private func collect(_ selected: [CopilotInventoryEntry], recognize: Bool, stamp: UUID) async throws -> ReadSelection {
        let names = Dictionary(grouping: selected) { $0.url.lastPathComponent.lowercased() }
        var result = ReadSelection()
        for entry in selected {
            try Task.checkCancellation()
            guard stamp == revision else { throw CopilotDocumentError.approval }
            let name = entry.url.lastPathComponent
            let prefix = names[name.lowercased()]?.count == 1 ? "" : String(localized: "File #\(entry.id)") + " · "
            do {
                let output = try await CopilotDocumentReader.read(entry, ocr: recognize)
                for part in output.passages {
                    result.passages.append(.init(id: result.passages.count + 1, fileID: entry.id, name: name,
                                                 location: prefix + part.location, text: part.text))
                }
                result.notices += output.warnings.map { "\(prefix)\(name) · \($0)" }
                if output.skippedPagesWithoutOCR { result.skippedPagesWithoutOCR = true }
            } catch let error as CopilotAnalysisError {
                throw error
            } catch {
                try Task.checkCancellation()
                let reason = (error as? LocalizedError)?.errorDescription ?? CopilotDocumentError.noContent.localizedDescription
                result.notices.append("\(prefix)\(name) · \(reason)")
            }
            try Task.checkCancellation()
            guard stamp == revision else { throw CopilotDocumentError.approval }
            readCount += 1
        }
        return result
    }

    private func install(_ list: [CopilotDocumentSource]) {
        sources = list
        originals = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.text) })
        selectedSources = Set(list.map(\.id))
        edits = [:]
        invalidateApproval()
    }

    func backToFiles() {
        guard let analysis, !analysis.busy, analysis.stage == .excerpts else { return }
        let offerOCR = omittedScans
        clearExcerpts()
        skippedPagesWithoutOCR = offerOCR
        analysis.notice = ""
        analysis.stage = .files
    }

    func text(for id: Int) -> String { edits[id] ?? originals[id] ?? "" }

    /// The editor permits deletion only. Enforce this independently of AppKit,
    /// including for composed and decomposed forms of the same visible text.
    func setText(_ value: String, for id: Int) {
        guard let analysis, analysis.stage == .excerpts, !analysis.busy, originals[id] != nil else { return }
        let old = text(for: id)
        guard !value.utf8.elementsEqual(old.utf8) else { return }
        var iterator = old.unicodeScalars.makeIterator()
        for scalar in value.unicodeScalars {
            var next = iterator.next()
            while next != nil && next != scalar { next = iterator.next() }
            guard next != nil else { return }
        }
        invalidateApproval()
        edits[id] = value
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { selectedSources.remove(id) }
    }

    func restore(_ id: Int) {
        guard analysis?.stage == .excerpts, analysis?.busy == false, edits[id] != nil else { return }
        invalidateApproval()
        edits[id] = nil
    }

    private var selection: [CopilotDocumentSource] {
        sources.compactMap { row in
            guard selectedSources.contains(row.id) else { return nil }
            return edits[row.id].map(row.replacingText) ?? row
        }
    }

    var characterCount: Int { selection.reduce(0) { $0 + $1.characterCount } }

    var withinLimits: Bool {
        guard (1...CopilotDocumentProtocol.passageLimit).contains(selectedSources.count) else { return false }
        let selected = selection
        return selected.count == selectedSources.count
            && selected.reduce(0) { $0 + $1.characterCount } <= CopilotDocumentProtocol.characterLimit
            && selected.allSatisfy { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// One passage per document in turn. Never enable an unchecked passage
    /// or silently shorten one to fill the remaining budget.
    func limitSelection() {
        guard analysis?.stage == .excerpts, analysis?.busy == false else { return }
        let selected = selection.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let groups = Dictionary(grouping: selected, by: \.fileID).values.sorted { ($0.first?.id ?? 0) < ($1.first?.id ?? 0) }
        var remaining = CopilotDocumentProtocol.characterLimit
        var limited = Set<Int>()
        for index in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where group.indices.contains(index) && limited.count < CopilotDocumentProtocol.passageLimit {
                let source = group[index]
                if source.characterCount <= remaining {
                    remaining -= source.characterCount
                    limited.insert(source.id)
                }
            }
        }
        selectedSources = limited
    }
}

extension CopilotDocuments {
    func invalidateApproval() {
        revision = UUID()
        if approval != nil { approval = nil }
    }

    var approved: Bool {
        get { approval != nil && approval == request }
        set {
            invalidateApproval()
            if newValue, canApprove { approval = request }
        }
    }

    private var request: CopilotDocumentRequest? {
        guard let analysis, let recipient = analysis.session?.analysisRecipient, recipient == analysis.boundRecipient else { return nil }
        return CopilotDocumentRequest(question: analysis.question, sources: selection, followUp: isFollowUp,
                                      recipient: recipient, german: LanguageManager.shared.current == .german)
    }

    var canApprove: Bool {
        guard let analysis, !analysis.busy, !analysis.needsDocumentRefresh, analysis.stage == .excerpts, analysis.canSend,
              !analysis.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              analysis.question.count <= 4000, analysis.question.utf8.count <= 16_000,
              analysis.boundRecipient == analysis.session?.analysisRecipient else { return false }
        return withinLimits
    }

    var canSubmit: Bool { approved && canApprove }

    func validate(_ submitted: CopilotDocumentRequest, approval stamp: UUID) throws {
        guard let analysis, analysis.stage == .excerpts, analysis.busy, revision == stamp, request == submitted else {
            throw CopilotDocumentError.approval
        }
        try analysis.checkContext()
    }

    func submit() {
        guard canSubmit, let submitted = approval, let analysis, let session = analysis.session,
              let inventory = analysis.inventory else { return }
        approval = nil
        let stamp = revision
        analysis.start { [self] state in
            let report = try await session.requestDocuments(submitted, inventory: inventory, approval: stamp)
            try validate(submitted, approval: stamp)
            reports.append(report)
            reportIndex = reports.count - 1
            state.stage = .results
            session.recordAnalysis(report.question, reply: transcript(report))
            clearExcerpts()
        }
    }

    private func transcript(_ report: CopilotDocumentReport) -> String {
        let cited = Set(report.findings.flatMap(\.sourceIDs))
        let sections = report.findings.map { finding in
            let references = finding.sourceIDs.map { "[\($0)]" }.joined(separator: " ")
            return "\(finding.title) · \(references)\n\(finding.summary)"
        }
        let references = report.sources.filter { cited.contains($0.id) }.map { "[\($0.id)] \($0.name) · \($0.location)" }
        return sections.joined(separator: "\n\n") + "\n\n" + references.joined(separator: "\n")
    }

    var current: CopilotDocumentReport? { reports.indices.contains(reportIndex) ? reports[reportIndex] : nil }

    func selectReport(id: UUID) {
        guard let analysis, !analysis.busy, analysis.stage == .results,
              let index = reports.firstIndex(where: { $0.id == id }) else { return }
        reportIndex = index
    }

    func followUp() {
        guard let analysis, !analysis.busy, analysis.stage == .results, let current else { return }
        clearExcerpts()
        isFollowUp = true
        install(current.sources)
        analysis.question = ""
        analysis.notice = ""
        analysis.stage = .excerpts
    }

    func showResults() {
        guard let analysis, !analysis.busy, [.files, .excerpts].contains(analysis.stage), current != nil else { return }
        clearExcerpts()
        analysis.notice = ""
        analysis.stage = .results
    }

    var canRename: Bool { current.map(CopilotReportPlan.canRename) ?? false }
    var canSort: Bool { current.map(CopilotReportPlan.canSort) ?? false }

    func planRename() { propose(rename: true) }
    func planSort() { propose(rename: false) }

    private func propose(rename: Bool) {
        guard let analysis, !analysis.busy, analysis.stage == .results, let current, let inventory = analysis.inventory else { return }
        analysis.start { [self] state in
            try await state.revalidate(inventory)
            let plan = try await rename ? CopilotReportPlan.rename(current, in: inventory) : CopilotReportPlan.sort(current, in: inventory)
            guard self.current?.id == current.id else { throw CopilotAnalysisError.stale }
            try state.propose(plan)
        }
    }

    /// The directory chooser cannot offer a destructive Replace button.
    /// The writer also enforces exclusive publication against racing changes.
    func save(_ format: CopilotReportFormat) {
        guard let analysis, !analysis.busy, analysis.stage == .results, let current else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Save Report")
        panel.message = String(localized: "Choose a folder for a new report. Existing files are kept.")
        let field = NSTextField(string: String(localized: "Report"))
        field.frame.size = NSSize(width: 260, height: 24)
        let suffix = NSTextField(labelWithString: "." + format.rawValue)
        let label = NSTextField(labelWithString: String(localized: "File name"))
        field.setAccessibilityLabel(label.stringValue)
        let stack = NSStackView(views: [label, field, suffix])
        field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        stack.frame.size = stack.fittingSize
        panel.accessoryView = stack
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let directory = panel.url, self.current?.id == current.id else { return }
        let stem = field.stringValue
        let name = stem.lowercased().hasSuffix(suffix.stringValue) ? stem : stem + suffix.stringValue
        guard CopilotParser.validFolderName(stem), CopilotParser.validFolderName(name) else {
            analysis.notice = CopilotDocumentError.badName.localizedDescription
            return
        }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        analysis.exportReport(current, to: url)
    }
}
