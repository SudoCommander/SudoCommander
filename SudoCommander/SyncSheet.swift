import SwiftUI

/// The "Synchronize Directories" sheet: shows the plan, lets the user tick
/// entries and runs the sync with progress.
struct SyncSheetView: View {
    @ObservedObject var session: SyncSession
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 540)
        .interactiveDismissDisabled(isRunningPhase)
    }

    // MARK: Header

    var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Synchronize Directories")
                .font(.headline)
            HStack(spacing: 8) {
                pathBadge(session.leftURL, role: leftRole)
                VStack(spacing: 4) {
                    directionToggle(
                        icon: "arrow.right",
                        isOn: session.syncToRight,
                        help: String(localized: "Synchronize to the right (left is source)"),
                        set: { session.setSyncToRight($0) }
                    )
                    directionToggle(
                        icon: "arrow.left",
                        isOn: session.syncToLeft,
                        help: String(localized: "Synchronize to the left (right is source)"),
                        set: { session.setSyncToLeft($0) }
                    )
                }
                pathBadge(session.rightURL, role: rightRole)
            }
            // Align on the first text baseline. With the default `.center`, a
            // checkbox whose label wraps to two lines would sit lower than the others.
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Toggle("Include Subdirectories", isOn: Binding(
                    get: { session.includeSubdirectories },
                    set: { session.setIncludeSubdirectories($0) }
                ))
                .help("Off: only the top level is compared — shared subfolders are left untouched")
                Toggle("Verify Content (SHA-256)", isOn: Binding(
                    get: { session.deepMode },
                    set: { session.setDeepMode($0) }
                ))
                .help("Off: compares size and modification date · On: compares same-size files by hash instead of date — slower, but exact")
                Toggle("Delete extras in destination (Trash)", isOn: Binding(
                    get: { session.includeDeletions },
                    set: { session.setIncludeDeletions($0) }
                ))
                .help(session.isBidirectional
                      ? "In both-directions mode there is no deletion — missing entries are added on both sides"
                      : "Move entries that exist only in the destination to the Trash (mirror)")
                .disabled(session.isBidirectional)
                Spacer()
            }
            .toggleStyle(.checkbox)
            .disabled(!isPlanPhase)
        }
        .padding()
    }

    private var leftRole: String {
        if session.isBidirectional { return String(localized: "Left") }
        return session.syncToRight
            ? String(localized: "Left (Source)")
            : String(localized: "Left (Destination)")
    }

    private var rightRole: String {
        if session.isBidirectional { return String(localized: "Right") }
        return session.syncToRight
            ? String(localized: "Right (Destination)")
            : String(localized: "Right (Source)")
    }

    /// A toggle button for one direction (→ or ←).
    ///
    /// The last active direction is disabled, so at least one stays on.
    private func directionToggle(
        icon: String,
        isOn: Bool,
        help: String,
        set: @escaping (Bool) -> Void
    ) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: set)) {
            Image(systemName: icon)
                .frame(width: 22)
        }
        .toggleStyle(.button)
        .accessibilityLabel(help)
        .help(help)
        .disabled(!isPlanPhase || (isOn && !session.isBidirectional))
    }

    private func pathBadge(_ url: URL, role: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(role)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(url.path)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .scanning(let note):
            VStack(spacing: 12) {
                ProgressView()
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .plan:
            if session.visibleEntries.isEmpty {
                VStack(spacing: 0) {
                    // Nothing to do, but the scan left areas out: show them
                    // instead of claiming that the folders are in sync.
                    if !session.readWarnings.isEmpty {
                        readWarningBanner
                    }
                    emptyPlanNote
                }
            } else {
                planList
            }

        case .running(let done, let total, let bytes, let current):
            VStack(spacing: 12) {
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                    .frame(maxWidth: 420)
                Text("\(done) of \(total) — \(Self.byteFormatter.string(fromByteCount: bytes))")
                    .font(.callout)
                if !current.isEmpty {
                    Text(current)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()

        case .finished(let result):
            VStack(spacing: 8) {
                let complete = !result.wasCancelled && result.failures.isEmpty
                Image(systemName: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(complete ? .green : .orange)
                    .accessibilityHidden(true)
                Text(result.completionHeading)
                    .font(.headline)
                Text("\(result.doneCount) entries synchronized.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !result.failures.isEmpty {
                    List(result.failureRows) { failure in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(failure.path)
                                .font(.system(.caption, design: .monospaced))
                            Text(failure.message)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()

        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "xmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.callout)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }

    /// The note of a plan without entries: "in sync" only if the scan left nothing out.
    private var emptyPlanNote: some View {
        VStack(spacing: 8) {
            Image(systemName: session.isInSync ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(session.isInSync ? .green : .orange)
                .accessibilityHidden(true)
            Text(session.isInSync ? String(localized: "Directories are in sync")
                                  : String(localized: "Not everything was compared"))
                .font(.headline)
            Text(session.skippedDirectoryCount > 0
                 ? String(localized: "\(session.identicalCount) identical entries · \(session.skippedDirectoryCount) folders skipped (without subdirectories) — nothing to do.")
                 : String(localized: "\(session.identicalCount) identical entries — nothing to do."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var planList: some View {
        VStack(spacing: 0) {
            if !session.readWarnings.isEmpty {
                readWarningBanner
            }
            planEntryList
        }
    }

    /// Orange banner listing the areas the plan excluded (see `SyncPlan.readWarnings`).
    private var readWarningBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(session.readWarnings.count) area(s) excluded from synchronization:")
                    .font(.caption.weight(.semibold))
                ForEach(session.readWarnings.prefix(3), id: \.self) { warning in
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if session.readWarnings.count > 3 {
                    Text("… and \(session.readWarnings.count - 3) more")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
    }

    private var planEntryList: some View {
        List {
            if session.isBidirectional {
                if !session.toRightEntries.isEmpty {
                    Section("→ To the right (\(session.toRightEntries.count))") {
                        ForEach(session.toRightEntries) { entryRow($0) }
                    }
                }
                if !session.toLeftEntries.isEmpty {
                    Section("← To the left (\(session.toLeftEntries.count))") {
                        ForEach(session.toLeftEntries) { entryRow($0) }
                    }
                }
                if !session.conflictEntries.isEmpty {
                    Section("Conflicts (\(session.conflictEntries.count)) — choose direction or skip") {
                        ForEach(session.conflictEntries) { conflictRow($0) }
                    }
                }
            } else {
                ForEach(session.visibleEntries) { entryRow($0) }
            }
        }
        .listStyle(.inset)
    }

    private func entryRow(_ entry: SyncEntry) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: bindingFor(entry))
                .toggleStyle(.checkbox)
                .labelsHidden()
            actionBadge(entry.action)
            entryRowCore(entry)
        }
    }

    /// A conflict row (two-way mode): a three-way choice → / – / ← instead of a checkbox.
    func conflictRow(_ entry: SyncEntry) -> some View {
        let replace = String(localized: "Replace") + " · "
        let conflict = String(localized: "Conflict") + " · " + entry.relativePath
        return HStack(spacing: 8) {
            Picker(conflict, selection: conflictBinding(entry)) {
                Image(systemName: "arrow.right")
                    .accessibilityLabel(replace + String(localized: "Right (Destination)"))
                    .tag(SyncDirection?.some(.leftToRight))
                Text("–")
                    .accessibilityLabel("Skip")
                    .tag(SyncDirection?.none)
                Image(systemName: "arrow.left")
                    .accessibilityLabel(replace + String(localized: "Left (Destination)"))
                    .tag(SyncDirection?.some(.rightToLeft))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 110)
            .help("→ replace right side · – skip · ← replace left side")
            actionBadge(entry.action)
            entryRowCore(entry)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(conflict)
    }

    private func entryRowCore(_ entry: SyncEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: entry.isDirectory ? "folder" : "doc")
                .foregroundStyle(.secondary)
                .font(.caption)
                .accessibilityLabel(entry.isDirectory ? Text("Folder") : Text("Document"))
            Text(entry.relativePath)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(entry.relativePath)
            Spacer()
            Text(entry.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            // Warns that the entry removes a destination folder, which is why "All"
            // skips such a replace. A conflict shows it only once a direction is chosen.
            if entry.replacesDestinationFolder && (entry.action == .replace || entry.isSelected) {
                Text("replaces a folder")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if entry.byteCount > 0 {
                Text(Self.byteFormatter.string(fromByteCount: entry.byteCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 76, alignment: .trailing)
            }
        }
    }

    private func conflictBinding(_ entry: SyncEntry) -> Binding<SyncDirection?> {
        Binding(
            get: {
                let current = session.entries.first(where: { $0.id == entry.id })
                return current?.isSelected == true ? current?.direction : nil
            },
            set: { session.setConflictChoice(id: entry.id, $0) }
        )
    }

    private func bindingFor(_ entry: SyncEntry) -> Binding<Bool> {
        Binding(
            get: { session.entries.first(where: { $0.id == entry.id })?.isSelected ?? false },
            set: { newValue in
                if let index = session.entries.firstIndex(where: { $0.id == entry.id }) {
                    session.entries[index].isSelected = newValue
                }
            }
        )
    }

    private func actionBadge(_ action: SyncEntry.Action) -> some View {
        let (text, color): (String, Color)
        switch action {
        case .copyNew: (text, color) = (String(localized: "New"), .green)
        case .replace: (text, color) = (String(localized: "Replace"), .orange)
        case .deleteExtra: (text, color) = (String(localized: "Delete"), .red)
        case .conflict: (text, color) = (String(localized: "Conflict"), .purple)
        }
        return Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
            .frame(width: 64)
    }

    // MARK: Footer

    var footer: some View {
        HStack(spacing: 12) {
            if isPlanPhase {
                Button("All") { session.setAllSelected(true) }
                    .fixedSize()
                Button("None") { session.setAllSelected(false) }
                    .fixedSize()
                // At the minimum sheet width, wrap the plan counts without compressing the actions.
                Text(summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if isDonePhase {
                Button("Close") { close() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { close() }
                    .fixedSize()
                    .keyboardShortcut(.cancelAction)
                    .disabled(session.isCancelling)
                Button("Synchronize") { session.run() }
                    .fixedSize()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isPlanPhase || session.selectedEntries.isEmpty)
            }
        }
        .padding()
    }

    private var summaryText: String {
        let selected = session.selectedEntries
        var parts: [String] = []
        if session.isBidirectional {
            let toRight = selected.filter { $0.direction == .leftToRight }.count
            let toLeft = selected.filter { $0.direction == .rightToLeft }.count
            let openConflicts = session.conflictEntries.filter { !$0.isSelected }.count
            if toRight > 0 { parts.append(String(localized: "\(toRight) → right")) }
            if toLeft > 0 { parts.append(String(localized: "\(toLeft) ← left")) }
            if openConflicts > 0 { parts.append(String(localized: "\(openConflicts) conflicts open")) }
        } else {
            let newCount = selected.filter { $0.action == .copyNew }.count
            let replaceCount = selected.filter { $0.action == .replace }.count
            let deleteCount = selected.filter { $0.action == .deleteExtra }.count
            if newCount > 0 { parts.append(String(localized: "\(newCount) new")) }
            if replaceCount > 0 { parts.append(String(localized: "\(replaceCount) replace")) }
            if deleteCount > 0 { parts.append(String(localized: "\(deleteCount) delete")) }
        }
        let bytes = Self.byteFormatter.string(fromByteCount: session.selectedByteCount)
        parts.append(bytes)
        parts.append(String(localized: "\(session.identicalCount) identical"))
        if session.skippedDirectoryCount > 0 {
            parts.append(String(localized: "\(session.skippedDirectoryCount) folders skipped"))
        }
        return parts.joined(separator: " · ")
    }

    private var isPlanPhase: Bool {
        if case .plan = session.phase { return true }
        return false
    }

    private var isRunningPhase: Bool {
        if case .running = session.phase { return true }
        return false
    }

    private var isDonePhase: Bool {
        switch session.phase {
        case .finished, .failed: return true
        default: return false
        }
    }

    private func close() {
        if isRunningPhase {
            // Keep the sheet open until DirectorySynchronizer.execute unwinds
            // so `onFinished` reloads the panels and panel commands stay blocked
            // while disk mutations finish.
            session.cancel()
            return
        }
        session.cancel()
        onClose()
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
}
