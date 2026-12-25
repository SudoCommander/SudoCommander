import SwiftUI

private extension CopilotAnalysisDefault {
    var label: String {
        switch self {
        case .ask: return String(localized: "Ask Every Time")
        case .active: return String(localized: "Active Panel")
        case .both: return String(localized: "Both Panels")
        }
    }
}

private extension CopilotInventoryScope {
    var label: String {
        switch self {
        case .selection: return String(localized: "Marked Items")
        case .folder: return String(localized: "One Folder")
        case .active: return String(localized: "Active Panel")
        case .both: return String(localized: "Both Panels")
        }
    }
}

/// A fixed scope is independent of permission to skip list review.
/// Keep the switch reachable for revocation even without a connection.
struct CopilotAnalysisSettings: View {
    @ObservedObject var analysis: CopilotAnalysis

    var body: some View {
        Section("Folder Analysis") {
            Picker("Default Scope", selection: $analysis.defaultScope) {
                ForEach(CopilotAnalysisDefault.allCases, id: \.self) { scope in
                    Text(verbatim: scope.label).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            Text("Active Panel and Both Panels also include items outside the current panel filters.")
                .foregroundStyle(Color.themeInfoText)
                .font(.callout)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Skip list review for typed folder requests", isOn: $analysis.skipReview)
                    .toggleStyle(.switch)
                    .disabled(!analysis.canSkipReview && !analysis.skipReview)
                if analysis.skipReview {
                    Text("This also applies to future folders. Sending shares names and metadata without another prompt.")
                        .foregroundStyle(Color.themeWarningText)
                } else if analysis.canSkipReview {
                    Text("You can still review the list with Analyze Folder. Every plan needs separate approval.")
                } else {
                    Text("Choose a fixed scope and connect a model to enable this option.")
                }
                if analysis.canSkipReview {
                    Text(verbatim: analysis.recipient)
                        .textSelection(.enabled)
                }
            }
            .font(.callout)
            .foregroundStyle(Color.themeInfoText)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CopilotReviewWarning: View {
    @ObservedObject var analysis: CopilotAnalysis

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Typed folder requests can send lists without review", systemImage: "exclamationmark.triangle.fill")
                .fontWeight(.medium)
            if analysis.canSkipReview {
                Text(verbatim: analysis.defaultScope.label + " · " + analysis.recipient)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(analysis.recipient)
            }
        }
        .font(.caption)
        .foregroundStyle(Color.themeWarningText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct CopilotAnalysisDisclosure: View {
    @ObservedObject var analysis: CopilotAnalysis

    var body: some View {
        Group {
            if analysis.skipReview && analysis.canSkipReview {
                Label("Sending includes names and metadata outside panel filters. No file contents.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.themeWarningText)
            } else {
                Label("Review the list locally before sharing anything.", systemImage: "checkmark.shield")
                    .foregroundStyle(Color.themeInfoText)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A checked box refers only to the complete plan on display, including
/// the source identities. A matching click consumes it before execution.
struct CopilotPlanApproval {
    private var approved: CopilotChangePlan?

    func includes(_ plan: CopilotChangePlan) -> Bool { approved == plan }

    mutating func set(_ plan: CopilotChangePlan?) { approved = plan }

    mutating func consume(_ plan: CopilotChangePlan, current: CopilotChangePlan?) -> Bool {
        defer { approved = nil }
        return includes(plan) && current == plan && !plan.changes.isEmpty
    }
}

/// The list grant and the write grant have different buttons and stages.
/// Neither is a default Return action, even when direct mode is enabled.
struct CopilotInventoryView: View {
    @ObservedObject var analysis: CopilotAnalysis
    @State private var approval = CopilotPlanApproval()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .disabled(analysis.needsDocumentRefresh && analysis.stage != .scope)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(18)
            if !analysis.notice.isEmpty {
                let message = Text(verbatim: analysis.notice)
                    .textSelection(.enabled)
                    .foregroundStyle(Color.themeWarningText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView { message }
                }
                .frame(maxHeight: 58)
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
            }
            Divider()
            footer
                .padding(16)
        }
        .frame(minWidth: analysis.isDocumentMode ? 900 : 760, idealWidth: analysis.isDocumentMode ? 960 : 840,
               minHeight: analysis.isDocumentMode ? 540 : 500, idealHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled()
        .onChange(of: analysis.plan) { _, _ in approval.set(nil) }
        .onChange(of: analysis.stage) { _, _ in approval.set(nil) }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Group {
                switch analysis.stage {
                case .scope:
                    if analysis.isDocumentMode {
                        Label("Analyze Documents", systemImage: "doc.text.magnifyingglass")
                    } else {
                        Label("Analyze Folder", systemImage: "folder")
                    }
                case .review: Label("Review Folder List", systemImage: "list.bullet.rectangle")
                case .files: Label("Choose Documents", systemImage: "doc.on.doc")
                case .excerpts: Label("Review Excerpts", systemImage: "text.quote")
                case .results: Label("Results and Sources", systemImage: "book")
                case .plan: Label("Review Changes", systemImage: "checklist")
                case .report: Label("Change Report", systemImage: "doc.text")
                }
            }
            .font(.title2.weight(.semibold))
            Spacer()
            if analysis.busy && !analysis.running {
                ProgressView().controlSize(.small)
            }
            if analysis.isDocumentMode && [.scope, .files, .excerpts, .results].contains(analysis.stage) {
                documentSteps
            } else if analysis.stage != .scope {
                Text(verbatim: analysis.scope.label)
                    .foregroundStyle(Color.themeInfoText)
                if analysis.recursive {
                    Label("Including subfolders", systemImage: "folder")
                        .foregroundStyle(Color.themeInfoText)
                }
            }
        }
        .padding(18)
    }

    private var documentSteps: some View {
        HStack(spacing: 10) {
            step(.scope, 1, String(localized: "Source"))
            step(.files, 2, String(localized: "Documents"))
            step(.excerpts, 3, String(localized: "Excerpts"))
            if analysis.canSend || analysis.stage == .results {
                step(.results, 4, String(localized: "Results"))
            }
        }
        .font(.callout)
    }

    private func step(_ stage: CopilotAnalysisStage, _ number: Int, _ title: String) -> some View {
        let current = analysis.stage == stage
        return Label(title, systemImage: "\(number).circle" + (current ? ".fill" : ""))
            .fontWeight(current ? .semibold : .regular)
            .foregroundStyle(current ? Color.themeAccentText : Color.themeInfoText)
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private var content: some View {
        switch analysis.stage {
        case .scope:
            CopilotScopePicker(analysis: analysis)
                .disabled(analysis.busy)
        case .review:
            if let inventory = analysis.inventory {
                CopilotInventoryReview(analysis: analysis, inventory: inventory)
            }
        case .files, .excerpts, .results:
            CopilotDocumentView(analysis: analysis)
        case .plan:
            if let plan = analysis.plan {
                CopilotPlanReview(analysis: analysis, plan: plan)
            }
        case .report:
            if let report = analysis.report {
                CopilotReportView(report: report)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if analysis.busy {
                Spacer()
                Button("Cancel") { analysis.cancel() }.keyboardShortcut(.cancelAction)
            } else if analysis.needsDocumentRefresh {
                if analysis.documents.current != nil {
                    Button("Results", action: analysis.documents.showResults)
                    Text("Save any results you need before refreshing. Only your question will be kept.")
                        .font(.callout)
                        .foregroundStyle(Color.themeInfoText)
                } else if analysis.stage != .scope {
                    Text("Refreshing clears the current selection and excerpts. Your question stays.")
                        .font(.callout)
                        .foregroundStyle(Color.themeInfoText)
                }
                Spacer()
                cancelButton
                Button("Refresh Document Scope", action: analysis.refreshDocumentScope)
                    .buttonStyle(.borderedProminent)
            } else {
                switch analysis.stage {
                case .scope:
                    Spacer()
                    cancelButton
                    Button(action: analysis.scan) {
                        if analysis.isDocumentMode { Text("Show File List") } else { Text("Review List") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!analysis.canScan)
                case .review:
                    Button("Change Scope…", action: analysis.changeScope)
                    Button(action: analysis.openDocuments) {
                        Label("Read Documents…", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(analysis.inventory?.entries.isEmpty != false)
                    Spacer()
                    cancelButton
                    if analysis.canSend, let inventory = analysis.inventory {
                        sendButton(inventory)
                    }
                case .files, .excerpts, .results:
                    CopilotDocumentActions(analysis: analysis)
                case .plan:
                    Button(action: analysis.backToReview) {
                        if analysis.isDocumentMode { Text("Back to Results") } else { Text("Back to List") }
                    }
                    Spacer()
                    if let plan = analysis.plan {
                        Toggle("I approve these changes once.", isOn: Binding(
                            get: { approval.includes(plan) },
                            set: { approval.set($0 ? plan : nil) }
                        ))
                        .disabled(!analysis.canExecute)
                        cancelButton
                        Button("Run Plan") {
                            guard analysis.canExecute, !analysis.busy, approval.consume(plan, current: analysis.plan) else { return }
                            analysis.execute()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!approval.includes(plan) || !analysis.canExecute)
                    } else {
                        cancelButton
                    }
                case .report:
                    Spacer()
                    Button("Done", action: analysis.cancel)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func sendButton(_ inventory: CopilotInventory) -> some View {
        let recipient = analysis.recipient
        let question = analysis.question
        return Button("Send List Once") {
            guard !analysis.busy, analysis.canSubmit, analysis.inventory == inventory, recipient == analysis.recipient,
                  question.utf8.elementsEqual(analysis.question.utf8) else { return }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return }
            analysis.submit()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!analysis.canSubmit)
    }

    private var cancelButton: some View {
        Button("Cancel", action: analysis.cancel)
            .keyboardShortcut(.cancelAction)
    }
}

private struct CopilotScopePicker: View {
    @ObservedObject var analysis: CopilotAnalysis

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if analysis.isDocumentMode {
                    Text("Where should Copilot look for documents?").font(.headline)
                } else {
                    Text("Choose what to inspect on this Mac. The first step only builds a local list.")
                }
                Picker("Scope", selection: $analysis.scope) {
                    ForEach(CopilotInventoryScope.allCases, id: \.self) { scope in
                        Text(verbatim: scope.label).tag(scope)
                            .disabled(analysis.isDocumentMode && unavailable(scope))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if analysis.scope == .active || analysis.scope == .both {
                    Text("Active Panel and Both Panels also include items outside the current panel filters.")
                        .foregroundStyle(Color.themeInfoText)
                }
                VStack(alignment: .leading, spacing: 10) {
                    if analysis.scope == .folder {
                        if let folder = analysis.selectedFolder {
                            CopilotRootLabel(fromLeft: analysis.fromLeft, url: folder)
                        } else {
                            Text("Select a single folder in the active panel first.")
                                .foregroundStyle(Color.themeWarningText)
                        }
                    } else {
                        CopilotRootLabel(fromLeft: analysis.fromLeft, url: analysis.source)
                        if analysis.scope == .both {
                            CopilotRootLabel(fromLeft: !analysis.fromLeft, url: analysis.destination)
                        } else if analysis.scope == .selection {
                            if analysis.selectionCount == 0 {
                                Text("Mark items in the active panel first.")
                                    .foregroundStyle(Color.themeWarningText)
                            } else {
                                Text("Marked items: \(analysis.selectionCount)")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                Toggle("Include subfolders", isOn: $analysis.recursive)
                if analysis.isDocumentMode {
                    documentTask
                } else {
                    Text("Check the list for private names before sending. File contents stay on this Mac.")
                        .foregroundStyle(Color.themeInfoText)
                }
                Label("Up to 250 entries. The list excludes hidden and sensitive items where identified.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(Color.themeInfoText)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func unavailable(_ scope: CopilotInventoryScope) -> Bool {
        switch scope {
        case .selection: return analysis.selectionCount == 0
        case .folder: return analysis.selectedFolder == nil
        case .both: return analysis.source == analysis.destination
        case .active: return false
        }
    }

    private var documentTask: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            if analysis.canSend {
                Text("What should Copilot find out?").font(.headline)
                TextField("Summarize each document separately and cite the relevant excerpts.", text: $analysis.question, axis: .vertical)
                    .lineLimit(2...3)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Text("You can edit your question when you review the excerpts.")
                    .foregroundStyle(Color.themeInfoText)
            } else {
                Label("Local preview only", systemImage: "lock").font(.headline)
                if analysis.session?.accountPending == true {
                    Text("For a report, close this window, load your ChatGPT account and reopen Analyze Documents.")
                } else {
                    Text("For a report, connect a model in Copilot Settings before choosing documents.")
                }
            }
            Label("Show File List checks names and file details on this Mac. You choose which files to read next.",
                  systemImage: "checkmark.shield")
                .foregroundStyle(Color.themeInfoText)
        }
    }
}

struct CopilotRootLabel: View {
    let fromLeft: Bool
    let url: URL

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label(fromLeft ? String(localized: "Left") : String(localized: "Right"), systemImage: "folder")
                .foregroundStyle(Color.themeAccentText)
                .frame(width: 78, alignment: .leading)
            Text(verbatim: url.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(url.path)
        }
    }
}

struct CopilotInventoryReview: View {
    @ObservedObject var analysis: CopilotAnalysis
    let inventory: CopilotInventory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CopilotRootLabel(fromLeft: analysis.fromLeft, url: inventory.request.source)
            if let destination = inventory.request.destination {
                CopilotRootLabel(fromLeft: !analysis.fromLeft, url: destination)
            }
            HStack(spacing: 18) {
                Text("Listed: \(inventory.entries.count)").fontWeight(.semibold)
                Text("Skipped: \(inventory.skipped)")
                    .foregroundStyle(inventory.skipped > 0 ? Color.themeWarningText : Color.themeInfoText)
                if inventory.truncated {
                    Label("Partial list. Only the listed entries can be sent.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.themeWarningText)
                } else {
                    filterNotice
                }
            }
            if inventory.truncated { filterNotice }
            HStack(alignment: .top, spacing: 14) {
                CopilotInventoryList(inventory: inventory, fromLeft: analysis.fromLeft)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("On This Mac").font(.subheadline.weight(.semibold))
                        Spacer(minLength: 4)
                        Button("Summarize", action: analysis.summarize)
                            .controlSize(.small)
                            .disabled(analysis.busy || inventory.entries.isEmpty)
                    }
                    Button("Plan Folders by File Type…", action: analysis.organize)
                        .disabled(analysis.busy || !analysis.canOrganize)
                    if !analysis.summary.isEmpty {
                        ScrollView {
                            Text(verbatim: analysis.summary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(width: 235, alignment: .leading)
            }
            .frame(maxWidth: .infinity, minHeight: 128, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            if analysis.canSend {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Recipient").fontWeight(.semibold)
                    Text(verbatim: analysis.recipient)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(analysis.recipient)
                }
                TextField("Question about this list", text: $analysis.question, axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(analysis.busy)
                Label("Shares your question, relative names, IDs, sides, types, sizes, dates, scope and omission counts. No file contents.",
                      systemImage: "checkmark.shield")
                    .foregroundStyle(Color.themeInfoText)
                    .font(.callout)
            } else {
                Label("Local analysis only. Connect a model in Copilot Settings to ask about this list.", systemImage: "lock")
                    .foregroundStyle(Color.themeInfoText)
                    .font(.callout)
            }
        }
    }

    @ViewBuilder private var filterNotice: some View {
        if inventory.request.scope == .active || inventory.request.scope == .both {
            Text("This list can include entries outside the panel filters.")
                .foregroundStyle(Color.themeInfoText)
                .font(.callout)
        }
    }
}

/// Show the reviewed relative names in full. An absolute path belongs to the
/// local header or the subsequent change preview, never to the list rows.
struct CopilotInventoryList: View {
    let inventory: CopilotInventory
    let fromLeft: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(inventory.entries) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: "#\(entry.id)")
                            .monospacedDigit()
                            .font(.caption)
                            .foregroundStyle(Color.themeInfoText)
                            .frame(width: 36, alignment: .trailing)
                        Image(systemName: entry.isDirectory ? "folder" : "doc")
                            .foregroundStyle(Color.themeAccentText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: entry.relativePath)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Text(verbatim: Self.metadata(for: entry, fromLeft: fromLeft))
                                .font(.caption)
                                .foregroundStyle(Color.themeInfoText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.vertical, 7)
                    Divider()
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            if inventory.entries.isEmpty {
                Text("No eligible entries").foregroundStyle(Color.themeInfoText)
            }
        }
    }

    // Keep the panel's unit language even when the app language differs from
    // the system region. The review needs exact bytes, without scaling to KB.
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = .useBytes
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    static func metadata(for entry: CopilotInventoryEntry, fromLeft: Bool) -> String {
        let left = entry.isTarget ? !fromLeft : fromLeft
        let side = left ? String(localized: "Left") : String(localized: "Right")
        let size = entry.isDirectory ? String(localized: "Folder") : byteFormatter.string(fromByteCount: entry.size)
        let date = dateFormatter.string(from: entry.modified)
        return "\(side) · \(size) · \(date)"
    }
}

struct CopilotPlanReview: View {
    @ObservedObject var analysis: CopilotAnalysis
    let plan: CopilotChangePlan

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                Text("Steps: \(plan.steps.count)").fontWeight(.semibold)
                Text("Changes: \(plan.changes.count)").fontWeight(.semibold)
                Spacer()
                if analysis.running {
                    Text("Progress: \(analysis.progress) of \(plan.changes.count)")
                        .monospacedDigit()
                }
            }
            if analysis.running {
                ProgressView(value: Double(analysis.progress), total: Double(max(1, plan.changes.count)))
            }
            Label("Completed changes will remain if you cancel or an error occurs.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Color.themeWarningText)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    CopilotChangeRows(changes: plan.changes)
                }
                .padding(.horizontal, 12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

/// Keep outcomes separate. An uncertain destination must be checked before
/// the user attempts any pending changes again.
struct CopilotReportView: View {
    let report: CopilotChangeReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                Text("Completed: \(report.completed.count)")
                Text("Pending: \(report.pending.count)")
                Text("Uncertain: \(report.uncertain.count)")
                    .foregroundStyle(report.uncertain.isEmpty ? Color.primary : Color.themeWarningText)
            }
            .font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !report.message.isEmpty {
                        Text(verbatim: report.message)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 12)
                    }
                    if !report.uncertain.isEmpty {
                        Label("Uncertain — check these paths before trying again", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.themeWarningText)
                            .font(.headline)
                            .padding(.top, 12)
                        CopilotChangeRows(changes: report.uncertain)
                    }
                    if !report.pending.isEmpty {
                        Text("Pending").font(.headline).padding(.top, 12)
                        CopilotChangeRows(changes: report.pending)
                    }
                    if !report.completed.isEmpty {
                        Text("Completed").font(.headline).padding(.top, 12)
                        CopilotChangeRows(changes: report.completed)
                    }
                }
                .padding(.horizontal, 12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

struct CopilotChangeRows: View {
    let changes: [CopilotChange]

    var body: some View {
        ForEach(changes) { change in
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(verbatim: Self.title(for: change.kind))
                    .foregroundStyle(Color.themeAccentText)
                    .fontWeight(.medium)
                    .frame(width: 130, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    if let source = change.source {
                        path(source, label: String(localized: "From"))
                    }
                    path(change.target, label: String(localized: "To"))
                }
            }
            .padding(.vertical, 10)
            Divider()
        }
    }

    private func path(_ url: URL, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
                .frame(width: 40, alignment: .leading)
            Text(verbatim: url.path)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func title(for kind: CopilotPlanKind) -> String {
        switch kind {
        case .createFolder: return String(localized: "Create Folder")
        case .copy: return String(localized: "Copy")
        case .move: return String(localized: "Move")
        case .rename: return String(localized: "Rename")
        }
    }
}
