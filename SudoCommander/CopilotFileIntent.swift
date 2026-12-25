import Foundation

/// A request describes roles. Only the Mac resolves a role to actual rows.
struct CopilotFileIntent: Equatable {
    enum Kind: String, CaseIterable {
        case copy, move, rename, view, edit, switchPanel

        var action: CopilotAction {
            switch self {
            case .copy: return .copy
            case .move: return .move
            case .rename: return .renameFile
            case .view: return .viewFile
            case .edit: return .editFile
            case .switchPanel: return .switchPanel
            }
        }
    }

    enum Source: Equatable { case current, named(String), result, archive, last, marked(Int?) }
    let kind: Kind
    var source: Source = .current
    var side: PanelSide?
    var name: String?
}

extension CopilotFileIntent {
    init(menu action: CopilotAction) throws {
        guard let kind = Kind.allCases.first(where: { $0.action == action }) else { throw CopilotFailure.unsafe }
        self.init(kind: kind)
    }

    static func isSingleFileTask(_ text: String) -> Bool {
        let group = #"\b(?:ordner|verzeichnisse?|dateien|folders?|directories|files|alle|all)\b"#
        let one = #"\b(?:datei|kopie|file|it|sie|archiv|archive)\b"#
        let operation = #"\b(?:kopier\w*|verschieb\w*|(?:um)?benenn\w*|copy|move|rename)\b"#
        return text.range(of: group, options: .regularExpression) == nil &&
            text.range(of: one, options: .regularExpression) != nil &&
            text.range(of: operation, options: .regularExpression) != nil
    }

    private var transfer: Bool { kind == .copy || kind == .move }

    func plan(in context: CopilotContext, previous: CopilotFileResult?) throws -> CopilotPlan {
        if kind == .switchPanel {
            guard name == nil, source == .current else { throw CopilotFailure.invalidArgument }
            let left = side.map { $0 == .left } ?? !context.fromLeft
            let destination = left ? context.left : context.right
            return CopilotPlan(action: .switchPanel, fromLeft: !left, items: [],
                               detail: "\(Self.label(left)) · \(destination.folder.path)", fileIntent: true)
        }
        let result = [.result, .archive, .last].contains(source) ? previous : nil
        let left = result?.fromLeft ?? context.fromLeft
        let panel = left ? context.left : context.right
        let peer = left ? context.right : context.left
        if let side {
            guard transfer else { throw CopilotFailure.invalidArgument }
            guard (side == .left) != left else { throw CopilotFailure.direction }
        }
        let items = try resolve(in: panel, previous: result)
        guard let file = items.first else { throw CopilotFailure.missing }
        let target = try finalName(for: file)
        let subject = items.count == 1 ? file.name : String(localized: "\(items.count) items selected")
        var detail = "\(Self.label(left)) · \(subject)"
        if transfer {
            let end = target ?? (items.count == 1 ? file.name : "")
            detail += "\n→ \(Self.label(!left)) · \(peer.folder.lastPathComponent) / \(end)"
            if kind == .copy && target != nil { detail += "\n" + String(localized: "The original stays unchanged.") }
        } else if let target {
            detail += "\n→ \(target)"
        }
        let folder = transfer ? peer.folder : panel.folder
        let output = target.map { folder.appendingPathComponent($0, isDirectory: false) }
        return CopilotPlan(action: kind.action, fromLeft: left, items: items, detail: detail, output: output,
                           previous: result, singleName: target, fileIntent: true)
    }

    private static func label(_ left: Bool) -> String {
        left ? String(localized: "Left") : String(localized: "Right")
    }

    private func resolve(in panel: CopilotContext.Panel, previous: CopilotFileResult?) throws -> [FileItem] {
        let items: [FileItem]
        switch source {
        case .current:
            guard panel.selection.count <= 1, let id = panel.selection.first ?? panel.cursor,
                  let file = panel.items.first(where: { $0.id == id }), !file.isParentEntry else {
                throw FileOperationError(message: String(localized: "Which file? Mark one file or place the cursor on it."))
            }
            items = [file]
        case .marked(let count):
            guard transfer, name == nil else { throw CopilotFailure.invalidArgument }
            items = panel.marked
            if let count, count != items.count {
                throw FileOperationError(message: String(localized: "You asked for \(count) files. \(items.count) are marked."))
            }
            guard !items.isEmpty, items.count == panel.selection.count else { throw CopilotFailure.missing }
        case .named(let literal):
            guard CopilotParser.validFolderName(literal) else { throw CopilotFailure.invalidName }
            items = panel.items.filter { $0.name == literal }
            guard items.count == 1 else {
                throw FileOperationError(message: String(localized: "I can’t find “\(literal)” in the active panel."))
            }
        case .result, .archive, .last:
            guard let previous, previous.matches(panel),
                  source != .result || previous.action == .copy,
                  source != .archive || previous.action == .packZip,
                  let item = panel.items.first(where: previous.isOutput)
            else {
                throw FileOperationError(message: String(localized: "Which result? Select the file and refer to it as the current file."))
            }
            items = [item]
        }
        guard items.allSatisfy({ $0.kind == .regularFile && !$0.isRecursiveSearchResult && $0.listedInode != nil }) else {
            throw CopilotFailure.unsafe
        }
        return items
    }

    private func finalName(for file: FileItem) throws -> String? {
        guard var name else { return nil }
        guard transfer || kind == .rename, CopilotParser.validFolderName(name) else { throw CopilotFailure.invalidName }
        let original = FileOperationService.stemAndExtension(of: file.name).ext
        if !original.isEmpty, FileOperationService.stemAndExtension(of: name).ext.isEmpty { name += "." + original }
        guard CopilotParser.validFolderName(name) else { throw CopilotFailure.invalidName }
        guard FileOperationService.stemAndExtension(of: name).ext == original else {
            throw FileOperationError(message: String(localized: "This change would alter the file extension of “\(file.name)”."))
        }
        return name
    }
}

/// A successful operation can provide the next source even on the opposite side.
/// Reloading to show the result is expected. Navigation or a new file at the
/// same path must invalidate the reference. Never serialize this object.
struct CopilotFileResult: Equatable {
    let url: URL
    let stamp: CopilotFileStamp
    let fromLeft: Bool
    let action: CopilotAction
    private let tab: FilePanelTab.ID
    private let navigation: UInt64

    init?(_ url: URL, preview: CopilotPreview) {
        let left = preview.action == .renameFile || preview.action == .multiRename ? preview.fromLeft : !preview.fromLeft
        let panel = left ? preview.context.left : preview.context.right
        guard panel.folder.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path,
              let stamp = try? CopilotFileStamp(url), !stamp.isDirectory else { return nil }
        self.url = url
        self.stamp = stamp
        fromLeft = left
        action = preview.action
        tab = panel.listing.tab
        navigation = panel.navigation
    }

    static func reference(in question: String) -> CopilotAction? {
        let text = question.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text.range(of: #"\b(?:die kopie|der kopie|die kopierte datei|the copy|the copied file)\b"#,
                      options: .regularExpression) != nil { return .copy }
        let archive = #"\b(?:das|dem|des|dieses|the|this) (?:erstellte[nms]? |created )?(?:zip[- ]?)?(?:archiv[s]?|archive)\b"#
        if text.range(of: archive, options: .regularExpression) != nil { return .packZip }
        return nil
    }

    /// Enumeration may spell /var as /private/var. The snapshot separately
    /// verifies the real parent and the entire change stamp before any write.
    func isOutput(_ item: FileItem) -> Bool {
        item.name == url.lastPathComponent && item.listedInode == stamp.identity.inode
    }

    func matches(_ panel: CopilotContext.Panel) -> Bool {
        panel.listing.tab == tab && panel.navigation == navigation &&
            panel.folder.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path
    }
}

extension CopilotRequest {
    var acceptsModelProposal: Bool {
        switch self {
        case .action(let action, _): return CopilotAction.modelActions.contains(action)
        case .file: return true
        default: return false
        }
    }

    func binding(_ result: CopilotFileResult?) -> CopilotRequest {
        guard case .file(let intent, _) = self, [.result, .archive, .last].contains(intent.source) else { return self }
        return .file(intent, previous: result)
    }
}
