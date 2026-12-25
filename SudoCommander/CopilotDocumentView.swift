import AppKit
import SwiftUI

/// The folder sheet owns navigation and cancellation. A document workflow
/// always stops first at the file list and then at the exact text to share.
struct CopilotDocumentView: View {
    @ObservedObject var analysis: CopilotAnalysis

    var body: some View {
        switch analysis.stage {
        case .files:
            if let inventory = analysis.inventory {
                CopilotDocumentFiles(analysis: analysis, inventory: inventory, documents: analysis.documents)
            }
        case .excerpts:
            CopilotExcerptView(analysis: analysis, documents: analysis.documents)
        case .results:
            CopilotDocumentResults(documents: analysis.documents)
                .disabled(analysis.busy)
        default:
            EmptyView()
        }
    }
}

/// Reading, submitting and saving are deliberately separate explicit clicks.
/// None of them inherits the default Return action of the surrounding window.
struct CopilotDocumentActions: View {
    @ObservedObject var analysis: CopilotAnalysis
    private var documents: CopilotDocuments { analysis.documents }

    var body: some View {
        switch analysis.stage {
        case .files:
            Button("Change Scope…", action: analysis.changeScope)
            if !documents.reports.isEmpty {
                Button("Results", action: documents.showResults)
            }
            Spacer()
            cancelButton
            if documents.canRetryWithOCR {
                if documents.warnings.isEmpty {
                    Button("Preview Text Locally", action: documents.read)
                }
                Button("Try Local OCR", action: documents.retryWithOCR)
                    .buttonStyle(.borderedProminent)
            } else if !documents.files.isEmpty {
                Button("Preview Text Locally", action: documents.read)
                    .disabled(!documents.canRead)
                    .buttonStyle(.borderedProminent)
            }
        case .excerpts:
            Button("Back to Files", action: documents.backToFiles)
            if !documents.reports.isEmpty {
                Button("Results", action: documents.showResults)
            }
            Spacer(minLength: 4)
            if analysis.canSend {
                Toggle("Approve once", isOn: Binding(
                    get: { documents.approved },
                    set: { value in
                        guard !value || documents.canApprove else { return }
                        documents.approved = value
                    }
                ))
                .disabled(!documents.approved && !documents.canApprove)
            }
            cancelButton
            if analysis.canSend { sendButton }
        case .results:
            reportActions
        default:
            EmptyView()
        }
    }

    private var sendButton: some View {
        let recipient = analysis.recipient
        let question = analysis.question
        return Button("Send Excerpts and Question") {
            guard analysis.stage == .excerpts, !analysis.busy, documents.approved, documents.canSubmit,
                  recipient == analysis.recipient, question.utf8.elementsEqual(analysis.question.utf8) else { return }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return }
            documents.submit()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!documents.canSubmit)
    }

    @ViewBuilder private var reportActions: some View {
        Menu {
            Button("Word (.docx)") { documents.save(.docx) }
            Button("Excel (.xlsx)") { documents.save(.xlsx) }
            Button("Markdown (.md)") { documents.save(.markdown) }
        } label: {
            Label("Save Report…", systemImage: "square.and.arrow.down")
        }
        .fixedSize()
        .help("Saves the question, findings and references without attaching excerpts.")
        Button("Plan Rename…", action: documents.planRename)
            .disabled(!documents.canRename)
        Button("Plan Sorting…", action: documents.planSort)
            .disabled(!documents.canSort)
        Spacer(minLength: 4)
        Button("Ask a Follow-Up…", action: documents.followUp)
            .help("Review and approve excerpts again. Earlier questions and answers are not added.")
        Button("Done", action: analysis.cancel)
            .keyboardShortcut(.cancelAction)
    }

    private var cancelButton: some View {
        Button("Cancel", action: analysis.cancel)
            .keyboardShortcut(.cancelAction)
    }
}

struct CopilotDocumentFiles: View {
    @ObservedObject var analysis: CopilotAnalysis
    let inventory: CopilotInventory
    @ObservedObject var documents: CopilotDocuments
    private var selectedPDF: Bool {
        documents.files.contains { documents.selectedFiles.contains($0.id) && $0.url.pathExtension.lowercased() == "pdf" }
    }

    var body: some View {
        let files = documents.files
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CopilotRootLabel(fromLeft: analysis.fromLeft, url: inventory.request.source)
                Spacer()
                if inventory.request.recursive {
                    Label("Including subfolders", systemImage: "folder").foregroundStyle(Color.themeInfoText)
                }
            }
            if let other = inventory.request.destination {
                CopilotRootLabel(fromLeft: !analysis.fromLeft, url: other)
            }
            HStack(spacing: 16) {
                Text("Selected: \(documents.selectedFiles.count) of \(files.count)").fontWeight(.semibold)
                if analysis.busy {
                    Text("Files read: \(documents.readCount)").monospacedDigit()
                }
                Spacer()
                Button {
                    documents.selectedFiles = Set(files.prefix(16).map(\.id))
                } label: {
                    if files.count > 16 { Text("Select First 16") } else { Text("Select All") }
                }
                .disabled(files.isEmpty || analysis.busy)
                Button("Clear Selection") { documents.selectedFiles = [] }
                    .disabled(documents.selectedFiles.isEmpty || analysis.busy)
            }
            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(files) { file in
                            row(file)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    if files.isEmpty {
                        VStack(spacing: 5) {
                            Text("No supported documents in this list.").fontWeight(.medium)
                            Text("Change the scope or include subfolders.")
                                .foregroundStyle(Color.themeInfoText)
                        }
                    }
                }
                omissions
                    .frame(width: 290)
            }
            if !documents.warnings.isEmpty && !analysis.needsDocumentRefresh { readProblem }
            if selectedPDF && !documents.canRetryWithOCR && (documents.warnings.isEmpty || documents.ocr) {
                Toggle("Use local text recognition (OCR) on scanned PDF pages", isOn: $documents.ocr)
                    .disabled(analysis.busy)
            }
            if !files.isEmpty && documents.selectedFiles.isEmpty {
                Text("Choose up to 16 documents to preview.").foregroundStyle(Color.themeInfoText)
            } else if !files.isEmpty {
                Label("Only selected files are read on this Mac. Nothing is sent during the preview.",
                      systemImage: "checkmark.shield")
                    .font(.callout)
                    .foregroundStyle(Color.themeInfoText)
            }
        }
    }

    var warningList: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Selection and OCR changes can clear the live warnings before SwiftUI lays out these rows.
            ForEach(Array(documents.warnings.enumerated()), id: \.offset) { _, warning in
                Text(verbatim: warning)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var readProblem: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(documents.canRetryWithOCR
                  ? String(localized: "No text to preview. Try text recognition on the scanned pages.")
                  : String(localized: "No text to preview. Check the files or choose different documents."),
                  systemImage: "exclamationmark.triangle")
                .fontWeight(.medium)
                .foregroundStyle(Color.themeWarningText)
            let reasons = warningList
            ViewThatFits(in: .vertical) {
                reasons.fixedSize(horizontal: false, vertical: true)
                ScrollView { reasons }
            }
            .frame(maxHeight: 65)
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private func row(_ file: CopilotInventoryEntry) -> some View {
        let checked = documents.selectedFiles.contains(file.id)
        return Toggle(isOn: Binding(
            get: { documents.selectedFiles.contains(file.id) },
            set: { value in
                guard !analysis.busy else { return }
                if value {
                    guard documents.selectedFiles.count < 16 else { return }
                    documents.selectedFiles.insert(file.id)
                } else {
                    documents.selectedFiles.remove(file.id)
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                let name = file.url.lastPathComponent
                let duplicate = documents.files.contains {
                    $0.id != file.id && $0.url.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
                }
                Text(verbatim: duplicate ? "#\(file.id) · \(file.relativePath)" : file.relativePath)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: CopilotInventoryList.metadata(for: file, fromLeft: analysis.fromLeft))
                    .font(.caption)
                    .foregroundStyle(Color.themeInfoText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .disabled(analysis.busy || (!checked && documents.selectedFiles.count >= 16))
        .padding(.vertical, 7)
    }

    private var omissions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Up to 16 files, 32 MiB each").font(.headline)
                Text(verbatim: "PDF · DOCX · XLSX · PPTX · TXT · CSV · MD · Markdown")
                    .foregroundStyle(Color.themeInfoText)
                if inventory.truncated {
                    Label("File list shortened at the inventory limit.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.themeWarningText)
                }
                if inventory.skipped > 0 { Text("Skipped in the folder scan: \(inventory.skipped)") }
                if documents.unsupportedCount > 0 { Text("Unsupported files: \(documents.unsupportedCount)") }
                if documents.oversizedCount > 0 { Text("Over 32 MiB: \(documents.oversizedCount)") }
                if inventory.request.scope == .active || inventory.request.scope == .both {
                    Text("This list can include entries outside the panel filters.")
                        .foregroundStyle(Color.themeInfoText)
                }
                if selectedPDF {
                    Divider()
                    Text("Each PDF is checked up to page 200, with OCR on at most 30 image pages.")
                }
                if documents.files.contains(where: { $0.url.pathExtension.lowercased() == "xlsx" }) {
                    Text("Spreadsheets use saved values. Hidden or protected content may be missing.")
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct CopilotExcerptView: View {
    @ObservedObject var analysis: CopilotAnalysis
    @ObservedObject var documents: CopilotDocuments
    @State private var selectedID: Int?

    private var activeSource: CopilotDocumentSource? {
        documents.sources.first { $0.id == selectedID } ?? documents.sources.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            selectionBar
            if documents.omittedScans && !analysis.needsDocumentRefresh {
                Text("Some PDF pages had no readable text. Go back to Files to try local OCR. Going back clears your edits.")
                    .font(.callout)
                    .foregroundStyle(Color.themeWarningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 16) {
                sourceList.frame(width: 308)
                if let source = activeSource {
                    editor(source)
                } else {
                    Text("No excerpts to review.").foregroundStyle(Color.themeInfoText)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            disclosure
        }
        .onAppear { selectedID = activeSource?.id }
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Selected: \(documents.selectedSources.count) of \(documents.sources.count)").fontWeight(.semibold)
                let maximum = CopilotDocumentProtocol.characterLimit
                let excerpts = CopilotDocumentProtocol.passageLimit
                Text("Characters: \(documents.characterCount) of \(maximum) · Max. \(excerpts) excerpts")
                    .font(.caption)
                    .foregroundStyle(documents.withinLimits ? Color.themeInfoText : Color.themeWarningText)
            }
            Spacer(minLength: 2)
            if !documents.warnings.isEmpty {
                CopilotDocumentNotices(warnings: documents.warnings)
            }
            Group {
                Button("Select All") {
                    let available = documents.sources.filter {
                        !documents.text(for: $0.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    documents.selectedSources = Set(available.map(\.id))
                }
                Button("Clear Selection") { documents.selectedSources = [] }
                Button("Limit Selection", action: documents.limitSelection)
                    .help("Keep a balanced selection from each file within the sending limits.")
            }
            .controlSize(.small)
            .disabled(analysis.busy)
        }
    }

    private var sourceList: some View {
        List(documents.sources, selection: $selectedID) { source in
            HStack(alignment: .top, spacing: 8) {
                Toggle("Include excerpt \(source.id)", isOn: Binding(
                    get: { documents.selectedSources.contains(source.id) },
                    set: { value in
                        guard !analysis.busy else { return }
                        if value {
                            documents.selectedSources.insert(source.id)
                        } else {
                            documents.selectedSources.remove(source.id)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(analysis.busy || documents.text(for: source.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "#\(source.id) · \(source.name)")
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: source.location)
                        .lineLimit(2)
                        .font(.caption)
                }
                .help(source.name + "\n" + source.location)
            }
            .padding(.vertical, 4)
            .tag(source.id)
        }
        .listStyle(.inset)
        .accessibilityLabel("Excerpts")
    }

    private func editor(_ source: CopilotDocumentSource) -> some View {
        let text = documents.text(for: source.id)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: "#\(source.id) · \(source.name)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(source.name)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button("Restore Original") { documents.restore(source.id) }
                    .controlSize(.small)
                    .disabled(analysis.busy || text.utf8.elementsEqual(source.text.utf8))
            }
            Text(verbatim: source.location)
                .lineLimit(2)
                .help(source.location)
                .textSelection(.enabled)
                .foregroundStyle(Color.themeInfoText)
            CopilotExcerptEditor(text: text, editable: !analysis.busy) { value in
                guard !analysis.busy, analysis.stage == .excerpts, activeSource?.id == source.id else { return text }
                documents.setText(value, for: source.id)
                return documents.text(for: source.id)
            }
            .id(source.id)
            Text("Select text and press Delete to remove it. The original file stays unchanged.")
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
        }
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Excerpts may include invisible text, for example from a PDF text layer.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Color.themeWarningText)
            if analysis.canSend {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Recipient").fontWeight(.semibold)
                    Text(verbatim: analysis.recipient)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(analysis.recipient)
                }
                TextField("Your question", text: $analysis.question, axis: .vertical)
                    .lineLimit(2...3)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(analysis.busy)
                Text("Sends your question and checked excerpts with IDs, names and references. Review any paths or personal data in them.")
                Text("No chat history. Sending cannot be undone. The provider may retain data despite store=false.")
                    .foregroundStyle(Color.themeInfoText)
            } else {
                Label("Local preview. Connect a model in Copilot Settings to send approved excerpts.", systemImage: "lock")
                    .foregroundStyle(Color.themeInfoText)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CopilotDocumentNotices: View {
    let warnings: [String]
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("Notices: \(warnings.count)", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Color.themeWarningText)
        }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Limits and omissions").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(warnings.indices, id: \.self) { index in
                            Text(verbatim: warnings[index])
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Divider()
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 440, height: 260)
        }
    }
}

/// Excerpts are evidence from the original file. A reviewer can delete text
/// but must not accidentally add a correction, pasted text or an auto-substitution.
final class CopilotExcerptTextView: NSTextView {
    var applyEdit: ((String) -> String)?

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard isEditable, affectedCharRange.length > 0, replacementString?.isEmpty == true else { return false }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func didChangeText() {
        super.didChangeText()
        if let accepted = applyEdit?(string) { display(accepted) }
    }

    func display(_ value: String) {
        guard !string.utf8.elementsEqual(value.utf8) else { return }
        string = value
        let start = NSRange(location: 0, length: 0)
        setSelectedRange(start)
        scrollRangeToVisible(start)
    }
}

private struct CopilotExcerptEditor: NSViewRepresentable {
    let text: String
    let editable: Bool
    let applyEdit: (String) -> String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let editor = CopilotExcerptTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        editor.isRichText = false
        editor.allowsUndo = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.textContainerInset = NSSize(width: 6, height: 8)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width, .height]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel(String(localized: "Excerpt to review"))
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? CopilotExcerptTextView else { return }
        editor.isEditable = editable
        editor.applyEdit = applyEdit
        editor.display(text)
    }
}

struct CopilotDocumentResults: View {
    @ObservedObject var documents: CopilotDocuments

    func reportChoices(selectedID: UUID) -> some View {
        // A pending menu can outlive the reports. Keep just its labels and stable IDs.
        let choices = documents.reports.enumerated().map { index, report in
            (id: report.id, title: "#\(index + 1) · \(report.question.prefix(120))")
        }
        return ForEach(choices, id: \.id) { choice in
            Button {
                documents.selectReport(id: choice.id)
            } label: {
                if choice.id == selectedID {
                    Label(choice.title, systemImage: "checkmark")
                } else {
                    Text(verbatim: choice.title)
                }
            }
        }
    }

    var body: some View {
        if let current = documents.current {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Your question").fontWeight(.semibold)
                    Menu {
                        reportChoices(selectedID: current.id)
                    } label: {
                        Text(verbatim: current.question)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .help(current.question)
                    .accessibilityLabel("Your question")
                }
                CopilotDocumentEvidence(report: current)
                    .id(current.id)
                Label("Check each claim against its cited text. File changes require separate approval.",
                      systemImage: "info.circle")
                    .foregroundStyle(Color.themeInfoText)
                    .font(.callout)
            }
        }
    }
}

/// A report retains a frozen copy of what was actually sent. Never resolve a
/// citation against the original file, a newer report or the editable draft.
struct CopilotDocumentEvidence: View {
    let report: CopilotDocumentReport
    @State private var selectedID: Int?

    static func citation(_ id: Int?, in report: CopilotDocumentReport) -> CopilotDocumentSource? {
        guard let id = id ?? report.findings.first?.sourceIDs.first,
              report.findings.contains(where: { $0.sourceIDs.contains(id) }) else { return nil }
        return report.sources.first { $0.id == id }
    }

    var body: some View {
        let current = Self.citation(selectedID, in: report)
        HStack(alignment: .top, spacing: 14) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: report.question)
                        .font(.callout)
                        .foregroundStyle(Color.themeInfoText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    ForEach(report.findings) { finding in
                        Divider()
                        findingView(finding, activeID: current?.id)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            if let current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Sent excerpt \(current.id)", systemImage: "text.quote")
                            .foregroundStyle(Color.themeAccentText)
                            .font(.headline)
                        Text(verbatim: current.name).fontWeight(.semibold)
                        Text(verbatim: current.location).foregroundStyle(Color.themeInfoText)
                        Divider()
                        Text(verbatim: current.text)
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .id(current.id)
                .frame(width: 345)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func findingView(_ finding: CopilotFinding, activeID: Int?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Group {
                Text(verbatim: finding.title).font(.title3.weight(.semibold))
                Text(verbatim: finding.summary)
                if !finding.audience.isEmpty {
                    Text("Audience").font(.subheadline.weight(.semibold))
                    Text(verbatim: finding.audience)
                }
                if !finding.objectives.isEmpty {
                    Text("Learning objectives").font(.subheadline.weight(.semibold))
                    Text(verbatim: finding.objectives)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(finding.sourceIDs, id: \.self) { id in
                    Button("Source \(id)") { selectedID = id }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(id == activeID ? Color.accentColor : Color.secondary)
                        .help(report.sources.first { $0.id == id }?.name ?? "")
                }
            }
        }
    }
}
