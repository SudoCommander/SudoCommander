import Darwin
import SwiftUI

extension CopilotDirectory {
    private struct VolumeAttributes {
        var length: UInt32 = 0
        var flags = vol_capabilities_attr_t()
    }

    private static var unsupportedRename: FileOperationError {
        FileOperationError(message: String(localized:
            "This volume cannot guarantee that existing files will be preserved. Choose a folder on an APFS volume."))
    }

    /// Check the *destination* through its pinned descriptor, without creating
    /// a probe file. An unknown capability leaves the exclusive syscall in
    /// charge. Never retry a failed exclusive rename with a weaker operation.
    func checkExclusiveRename() throws {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var result = VolumeAttributes()
        let size = MemoryLayout<VolumeAttributes>.size
        let mask = UInt32(VOL_CAP_INT_RENAME_EXCL)
        // Index 1 is VOL_CAPABILITIES_INTERFACES in both imported C tuples.
        guard fgetattrlist(descriptor, &attributes, &result, size, 0) == 0,
              result.length == size, result.flags.valid.1 & mask != 0 else { return }
        guard result.flags.capabilities.1 & mask != 0 else { throw Self.unsupportedRename }
    }

    func renameExclusively(_ source: String, from folder: CopilotDirectory, as name: String) throws {
        try Task.checkCancellation()
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        guard renameatx_np(folder.descriptor, source, descriptor, name, flags) == 0 else {
            let failure = errno
            if failure == ENOTSUP { throw Self.unsupportedRename }
            throw POSIXFileSystemError(code: failure, message: name)
        }
    }
}

/// A batch is always an independent local sheet. No pattern or new name
/// can enter this dialog through a model reply.
struct CopilotRenameRule: Equatable {
    var prefix = ""
    var suffix = ""
    var find = ""
    var replacement = ""
    var numbered = false
    var first = 1

    func name(for item: FileItem, index: Int, count: Int) -> String {
        let (base, ext) = item.kind == .directory ? (item.name, "") : FileOperationService.stemAndExtension(of: item.name)
        let stem = find.isEmpty ? base : base.replacingOccurrences(of: find, with: replacement)
        let width = max(2, String(first + count - 1).count)
        let serial = numbered ? String(format: "%0*d_", width, first + index) : ""
        return prefix + serial + stem + suffix + (ext.isEmpty ? "" : "." + ext)
    }
}

struct CopilotRenameRequest: Identifiable {
    let id = UUID()
    let preview: CopilotPreview
    let items: [FileItem]
    let folder: URL
    let otherFolder: URL

    struct Row: Identifiable {
        let item: FileItem
        let target: String
        var id: String { item.id }
        var changes: Bool { item.name != target }
    }

    func rows(for rule: CopilotRenameRule) -> [Row] {
        items.enumerated().map { index, item in
            Row(item: item, target: rule.name(for: item, index: index, count: items.count))
        }
    }

    static var stale: FileOperationError {
        FileOperationError(message: String(localized: "The files or panels changed. Request a new preview."))
    }

    /// Check the entire list before the first write. The target must still
    /// be absent at the final exclusive rename, even for broken symlinks.
    private func checkedRows(_ rows: [Row], at parent: CopilotDirectory) async throws -> [Row] {
        guard preview.action == .multiRename || preview.action == .renameFile, !items.isEmpty else { throw Self.stale }
        try parent.checkExclusiveRename()
        let changes = rows.filter(\.changes)
        guard !changes.isEmpty else { return [] }
        try await preview.validateRename()
        let names = changes.map(\.target)
        guard Set(names).count == names.count,
              VolumeNameRules.collisions(names, caseSensitive: VolumeNameRules.caseSensitive(at: folder)).isEmpty else {
            throw FileOperationError(message: String(localized: "Two entries would receive the same name."))
        }
        let listing = POSIXFileSystem.storedNameListing(in: folder)
        for row in changes {
            try Task.checkCancellation()
            guard CopilotParser.validFolderName(row.target) else {
                throw FileOperationError(message: String(localized: "Invalid destination name: “\(row.target)”"))
            }
            if row.item.kind == .regularFile,
               FileOperationService.stemAndExtension(of: row.item.name).ext !=
                FileOperationService.stemAndExtension(of: row.target).ext {
                let message = String(localized: "This change would alter the file extension of “\(row.item.name)”.")
                throw FileOperationError(message: message)
            }
            guard !listing.twins.contains(row.item.name), let stored = listing.names[row.item.name] else { throw Self.stale }
            if row.item.kind == .directory, FileOperationService().isDirectory(otherFolder, withinOrEqualTo: row.item.url) {
                throw FileOperationError(message: String(localized: "The other panel is inside a folder you want to rename."))
            }
            try checkSource(row, name: stored, at: parent)
            var info = stat()
            guard listing.names[row.target] == nil,
                  fstatat(parent.descriptor, row.target, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw FileOperationError(message: String(localized: "The name “\(row.target)” is unavailable."))
            }
        }
        return changes
    }

    private func checkSource(_ row: Row, name: String, at parent: CopilotDirectory) throws {
        try parent.check()
        var info = stat()
        guard row.item.kind == .regularFile || row.item.kind == .directory,
              !row.item.isRecursiveSearchResult, name != ".", name != "..", !name.contains("/"),
              fstatat(parent.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              preview.matchesSource(row.item.url, info: info),
              info.st_mode & S_IFMT == (row.item.kind == .directory ? S_IFDIR : S_IFREG) else {
            throw Self.stale
        }
    }

    func validate(_ rule: CopilotRenameRule) async throws -> Int {
        let parent = try CopilotDirectory(folder, expected: preview.sourceDirectoryID)
        return try await checkedRows(rows(for: rule), at: parent).count
    }

    private func singleRow(_ target: String) throws -> Row {
        guard items.count == 1, let item = items.first, item.kind == .regularFile, target != item.name else { throw Self.stale }
        return Row(item: item, target: target)
    }

    func validateSingle(_ target: String) async throws {
        let parent = try CopilotDirectory(folder, expected: preview.sourceDirectoryID)
        _ = try await checkedRows([singleRow(target)], at: parent)
    }

    func runSingle(_ target: String, progress: FileOperationService.ProgressCallback) async throws -> Int {
        try await run(rows: [singleRow(target)], progress: progress)
    }

    /// An exclusive rename protects the target name, but a different source
    /// may have appeared since the last check. Never roll back an uncertain write.
    private func checkResult(_ row: Row, name: String, at parent: CopilotDirectory) throws {
        var info = stat()
        guard let expected = preview.itemIdentity(row.item.url),
              fstatat(parent.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == expected.device, info.st_ino == expected.inode,
              (try? CopilotFileStamp(folder).identity) == parent.identity else {
            let message = String(localized: "The result could not be verified. Check the affected paths before continuing.")
            throw FileOperationError(message: message + "\n\(row.item.name) → \(name)")
        }
    }

    func run(_ rule: CopilotRenameRule, progress: FileOperationService.ProgressCallback) async throws -> Int {
        try await run(rows: rows(for: rule), progress: progress)
    }

    private func run(rows: [Row], progress: FileOperationService.ProgressCallback) async throws -> Int {
        let parent = try CopilotDirectory(folder, expected: preview.sourceDirectoryID)
        defer { withExtendedLifetime(parent) {} }
        let changes = try await checkedRows(rows, at: parent)
        let listing = POSIXFileSystem.storedNameListing(in: folder)
        try await preview.validateRename()
        var previous: (row: Row, name: String)?
        for (index, row) in changes.enumerated() {
            await progress(OperationProgress(currentItem: index, totalItems: changes.count, itemName: row.item.name,
                                             bytesDone: 0, bytesTotal: nil))
            if let previous { try checkResult(previous.row, name: previous.name, at: parent) }
            let target: String
            do {
                guard let source = listing.names[row.item.name], !listing.twins.contains(row.item.name) else { throw Self.stale }
                try checkSource(row, name: source, at: parent)
                target = POSIXFileSystem.name(row.target, like: source)
                try parent.renameExclusively(source, from: parent, as: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let total = changes.count
                throw FileOperationError(message: String(localized: "Renamed \(index) of \(total) items. The rest were stopped.")
                    + "\n" + error.localizedDescription)
            }
            try checkResult(row, name: target, at: parent)
            previous = (row, target)
        }
        return changes.count
    }
}

extension AppViewModel {
    func openCopilotRename(items: [FileItem], preview: CopilotPreview) -> String {
        guard !commandsBlockedBySheet, !isFileOperationActive, !items.isEmpty, preview.action == .multiRename,
              preview.context == CopilotActions.context(self) else { return CopilotRenameRequest.stale.localizedDescription }
        copilotRenameRequest = CopilotRenameRequest(preview: preview, items: items, folder: activePanel.currentURL,
                                                    otherFolder: inactivePanel.currentURL)
        return String(localized: "Review the new names before renaming.")
    }

    /// Only the sheet that owns this request may consume it, exactly once.
    func confirmCopilotRename(_ request: CopilotRenameRequest, rule: CopilotRenameRule) {
        guard copilotRenameRequest?.id == request.id else { return }
        copilotRenameRequest = nil
        guard !isFileOperationActive, !isDeepCompareActive, onboardingStepIndex == nil,
              request.preview.context == CopilotActions.context(self) else {
            statusMessage = CopilotRenameRequest.stale.localizedDescription
            return
        }
        runAsyncOperation(kind: .rename, destinationName: nil, operation: { progress in
            try await request.run(rule, progress: progress)
        }, successMessage: { count in
            String(localized: "Renamed \(count) items.")
        }, completion: { [weak self] in
            self?.reloadPanels(showing: request.folder)
        })
    }
}

/// Show the old and new names in panel order. A rule change immediately
/// disables Rename until a fresh local preflight has finished.
struct CopilotRenameView: View {
    @EnvironmentObject private var app: AppViewModel
    let request: CopilotRenameRequest
    @State private var rule = CopilotRenameRule()
    @State private var verified: CopilotRenameRule?
    @State private var message = ""
    @State private var count = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Rename Selected Items", systemImage: "pencil")
                .font(.title2.weight(.semibold))
            Text(verbatim: request.folder.path)
                .foregroundStyle(Color.themeInfoText)
                .lineLimit(1).truncationMode(.middle).help(request.folder.path)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Prefix")
                    TextField("Before the name", text: $rule.prefix)
                    Text("Suffix")
                    TextField("After the name", text: $rule.suffix)
                }
                GridRow {
                    Text("Find")
                    TextField("Exact text", text: $rule.find)
                    Text("Replace")
                    TextField("Replacement text", text: $rule.replacement)
                        .disabled(rule.find.isEmpty)
                }
            }
            .autocorrectionDisabled()
            HStack {
                Toggle("Number in list order", isOn: $rule.numbered)
                Stepper(value: $rule.first, in: 1...9999) {
                    Text("Start at \(rule.first)")
                }
                .fixedSize()
                .disabled(!rule.numbered)
                Spacer()
                Text("File extensions stay unchanged.").foregroundStyle(Color.themeInfoText)
            }
            Table(request.rows(for: rule)) {
                TableColumn("Current Name") { row in
                    Text(verbatim: row.item.name).help(row.item.name)
                }
                TableColumn("New Name") { row in
                    Text(verbatim: row.target).help(row.target)
                        .foregroundStyle(row.changes ? Color.themeAccentText : Color.secondary)
                }
            }
            .frame(minHeight: 220)
            HStack {
                if verified != rule {
                    ProgressView().controlSize(.small)
                } else if !message.isEmpty {
                    Text(verbatim: message).foregroundStyle(Color.themeWarningText)
                        .fixedSize(horizontal: false, vertical: true)
                } else if count == 0 {
                    Text("Change a name to enable Rename.").foregroundStyle(Color.themeInfoText)
                } else {
                    Text("\(count) items will be renamed.").foregroundStyle(Color.themeInfoText)
                }
                Spacer()
                Button("Cancel") { app.copilotRenameRequest = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") {
                    guard verified == rule, count > 0 else { return }
                    app.confirmCopilotRename(request, rule: rule)
                }
                .disabled(verified != rule || count == 0)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 780, minHeight: 460, idealHeight: 500)
        .task(id: rule) {
            let input = rule
            count = 0
            message = ""
            verified = nil
            do {
                try await Task.sleep(for: .milliseconds(130))
                let result = try await request.validate(input)
                try Task.checkCancellation()
                guard input == rule else { return }
                count = result
            } catch {
                guard !Task.isCancelled, input == rule else { return }
                message = error.localizedDescription
            }
            verified = input
        }
    }
}
