import Darwin
import Foundation
import UniformTypeIdentifiers

/// A model can propose operations on numbered rows only. Even the local
/// organizer goes through the same resolution, preview and execution checks.
enum CopilotPlanEngine {
    static func organize(_ inventory: CopilotInventory) async throws -> CopilotChangePlan {
        let files = inventory.entries.filter { !$0.isTarget && !$0.isDirectory && !$0.relativePath.contains("/") }
        guard !files.isEmpty else { throw PlanFailure.noFiles }
        let groups = Dictionary(grouping: files) { entry in
            let ext = entry.url.pathExtension.uppercased()
            return PlanBuilder.validName(ext) && ext.allSatisfy({ $0.isLetter || $0.isNumber })
                ? ext : String(localized: "Other Files")
        }
        guard groups.count <= 12 else { throw PlanFailure.types }
        var steps: [CopilotPlanStep] = []
        for name in groups.keys.sorted() {
            guard let entries = groups[name] else { throw PlanFailure.invalid }
            steps.append(.init(kind: .createFolder, ids: [], isTarget: false, folder: "", name: name))
            steps.append(.init(kind: .move, ids: entries.map(\.id), isTarget: false, folder: name, name: ""))
        }
        return try await prepare(steps, in: inventory)
    }

    static func prepare(_ steps: [CopilotPlanStep], in inventory: CopilotInventory) async throws -> CopilotChangePlan {
        let actions = try await resolve(steps, in: inventory)
        return CopilotChangePlan(inventory: inventory, steps: steps, changes: actions.map(\.change))
    }

    /// Renew the inventory including both roots. Never take a URL or a file
    /// stamp from a decoded step, or execute a cached or edited preview row.
    private static func resolve(_ steps: [CopilotPlanStep], in inventory: CopilotInventory) async throws -> [PlannedWrite] {
        try Task.checkCancellation()
        guard !steps.isEmpty, steps.count <= 24, inventory.entries.count <= 250,
              steps.allSatisfy({ $0.ids.count <= 250 }),
              steps.reduce(0, { $0 + max($1.ids.count, 1) }) <= 250 else { throw PlanFailure.limit }
        let current = try await CopilotInventoryScanner.scan(inventory.request)
        guard current == inventory else { throw CopilotAnalysisError.stale }
        var builder = try PlanBuilder(current)
        for step in steps { try builder.add(step) }
        try Task.checkCancellation()
        return builder.actions
    }

    /// The caller consumes the user's one-time confirmation before entering
    /// here. A stopped batch is never retried or rolled back automatically.
    static func run(_ plan: CopilotChangePlan, progress: @escaping @Sendable (Int) async -> Void) async -> CopilotChangeReport {
        await run(plan, beforePublish: nil, progress: progress)
    }

    /// Matches the archive service's test seam for a concurrent filesystem
    /// change between creating a temporary entry and publishing it.
    static func run(_ plan: CopilotChangePlan, beforePublish: (@Sendable (URL, URL) throws -> Void)?,
                    progress: @escaping @Sendable (Int) async -> Void) async -> CopilotChangeReport {
        var execution = PlanExecution(inventory: plan.inventory)
        do {
            let actions = try await resolve(plan.steps, in: plan.inventory)
            guard actions.map(\.change) == plan.changes else { throw CopilotAnalysisError.stale }
            for action in actions {
                try Task.checkCancellation()
                try execution.perform(action, beforePublish: beforePublish)
                await progress(execution.completed.count)
                try execution.confirmLast()
            }
            return execution.report(plan, error: nil)
        } catch {
            return execution.report(plan, error: error)
        }
    }
}

private enum PlanFailure: LocalizedError {
    case noFiles, types, limit, invalid, duplicate, overlap, differentVolumes, uncertain
    case occupied(String), temporary(String)

    var errorDescription: String? {
        switch self {
        case .noFiles:
            return String(localized: "No eligible files at the top level of the source folder.")
        case .types:
            return String(localized: "Choose at most 12 file types. Each type needs a new folder and a move step.")
        case .limit:
            return String(localized: "A plan needs 1 to 24 steps and at most 250 changes, including new folders.")
        case .invalid:
            return String(localized: "Invalid plan. Use listed file IDs, new folder names and unchanged file extensions.")
        case .duplicate:
            return String(localized: "Each source file can appear only once in a plan.")
        case .overlap:
            return String(localized: "Choose two separate folders. Neither folder may contain the other.")
        case .differentVolumes:
            return String(localized: "A plan can move files only on the same volume.")
        case .occupied(let name):
            return String(localized: "The name “\(name)” is unavailable.")
        case .uncertain:
            return String(localized: "The result could not be verified. Check the affected paths before continuing.")
        case .temporary(let path):
            return String(localized: "A temporary item could not be verified or removed. Check “\(path)”.")
        }
    }

    var needsReview: Bool {
        switch self {
        case .uncertain, .temporary: return true
        default: return false
        }
    }
}

/// Keep the spelling obtained from the directory entry for descriptor-based
/// syscalls. Foundation can normalize the last component when building a URL.
private struct PlannedWrite {
    let change: CopilotChange
    let file: CopilotInventoryEntry?
    let name: String

    var sourceName: String { file?.relativePath.components(separatedBy: "/").last ?? "" }
}

private struct PlanBuilder {
    private let inventory: CopilotInventory
    private let roots: [Bool: CopilotDirectory]
    private var entries: [Int: CopilotInventoryEntry] = [:]
    private var used: [dev_t: Set<ino_t>] = [:]
    private var targets: Set<String> = []
    private var created: [Bool: Set<String>] = [:]
    private(set) var actions: [PlannedWrite] = []

    init(_ inventory: CopilotInventory) throws {
        self.inventory = inventory
        let request = inventory.request
        let source = try CopilotDirectory(request.source, expected: inventory.sourceStamp.identity)
        var roots = [false: source]
        if request.scope == .both {
            guard let url = request.destination, let stamp = inventory.destinationStamp else { throw PlanFailure.invalid }
            let other = try CopilotDirectory(url, expected: stamp.identity)
            let service = FileOperationService()
            guard source.identity != other.identity, !service.isDirectory(url, withinOrEqualTo: request.source),
                  !service.isDirectory(request.source, withinOrEqualTo: url) else { throw PlanFailure.overlap }
            roots[true] = other
        } else if request.destination != nil || inventory.destinationStamp != nil {
            throw PlanFailure.invalid
        }
        self.roots = roots
        for entry in inventory.entries {
            guard entry.id > 0, entries[entry.id] == nil, roots[entry.isTarget] != nil else { throw PlanFailure.invalid }
            entries[entry.id] = entry
        }
    }

    static func validName(_ name: String) -> Bool {
        CopilotParser.validFolderName(name) && CopilotInventoryScanner.allowedName(name)
    }

    /// A package would be excluded by the inventory check as soon as the
    /// newly created directory became a parent for a later step. Check all
    /// registered types without creating a probe. Xcode may not be installed.
    private static func validFolder(_ name: String) -> Bool {
        guard validName(name) else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return true }
        guard ext != "xcodeproj", ext != "app" else { return false }
        let types = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
        return !types.contains { $0.conforms(to: .package) || $0.conforms(to: .bundle) }
    }

    mutating func add(_ step: CopilotPlanStep) throws {
        try Task.checkCancellation()
        guard let root = roots[step.isTarget] else { throw PlanFailure.invalid }
        switch step.kind {
        case .createFolder:
            guard step.ids.isEmpty, step.folder.isEmpty, Self.validFolder(step.name) else { throw PlanFailure.invalid }
            try reserve(.createFolder, file: nil, in: root.url, name: step.name, root: root)
            created[step.isTarget, default: []].insert(step.name)
        case .copy, .move:
            guard !step.ids.isEmpty, step.name.isEmpty else { throw PlanFailure.invalid }
            var parent = root.url
            if !step.folder.isEmpty {
                guard Self.validName(step.folder),
                      let folder = created[step.isTarget]?.first(where: { $0.utf8.elementsEqual(step.folder.utf8) }) else {
                    throw PlanFailure.invalid
                }
                parent = root.url.appendingPathComponent(folder, isDirectory: true)
            }
            for id in step.ids {
                let file = try consume(id)
                if step.kind == .move, file.stamp.identity.device != root.identity.device { throw PlanFailure.differentVolumes }
                let name = file.relativePath.components(separatedBy: "/").last ?? ""
                try reserve(step.kind, file: file, in: parent, name: name, root: root, newParent: !step.folder.isEmpty)
            }
        case .rename:
            guard !step.isTarget, step.folder.isEmpty, step.ids.count == 1, let id = step.ids.first,
                  Self.validName(step.name) else { throw PlanFailure.invalid }
            let file = try consume(id)
            guard let origin = roots[file.isTarget],
                  FileOperationService.stemAndExtension(of: file.url.lastPathComponent).ext ==
                    FileOperationService.stemAndExtension(of: step.name).ext else { throw PlanFailure.invalid }
            try reserve(.rename, file: file, in: file.url.deletingLastPathComponent(), name: step.name, root: origin)
        }
    }

    private mutating func consume(_ id: Int) throws -> CopilotInventoryEntry {
        try Task.checkCancellation()
        guard let file = entries[id], !file.isDirectory, let root = roots[file.isTarget],
              file.stamp.identity.device == root.identity.device else { throw PlanFailure.invalid }
        guard used[file.stamp.identity.device, default: []].insert(file.stamp.identity.inode).inserted else {
            throw PlanFailure.duplicate
        }
        let parts = file.relativePath.components(separatedBy: "/")
        var info = stat()
        guard parts.count == 1 || inventory.request.recursive, parts.allSatisfy(CopilotInventoryScanner.allowedName),
              root.url.appendingPathComponent(file.relativePath, isDirectory: false).path == file.url.path,
              lstat(file.url.path, &info) == 0, info.st_flags & POSIXFileSystem.lockFlags == 0,
              try CopilotInventoryScanner.validate(file.url) == file.stamp else { throw CopilotAnalysisError.stale }
        return file
    }

    private mutating func reserve(_ kind: CopilotPlanKind, file: CopilotInventoryEntry?, in parent: URL, name: String,
                                  root: CopilotDirectory, newParent: Bool = false) throws {
        try root.check()
        try root.checkExclusiveRename()
        let sensitive = VolumeNameRules.caseSensitive(at: root.url) == true
        let key = parent.path + "/" + (sensitive ? name : VolumeNameRules.folded(name))
        guard targets.insert(key).inserted else { throw PlanFailure.occupied(name) }
        let target = parent.appendingPathComponent(name, isDirectory: kind == .createFolder)
        guard target.lastPathComponent == name else { throw PlanFailure.invalid }
        if !newParent { try CopilotDirect.requireAvailable(target) }
        let change = CopilotChange(id: actions.count + 1, kind: kind, source: file?.url, target: target)
        actions.append(PlannedWrite(change: change, file: file, name: name))
    }
}

/// Directory timestamps change as the plan progresses. Keep the approved
/// identities, including each folder we create. Never discover a new parent
/// from the filesystem between two steps.
private struct PlanExecution {
    private var directories: [String: DirectoryWatcher.Identity] = [:]
    private var receipts: [Int: CopilotFileStamp] = [:]
    private(set) var completed: [CopilotChange] = []

    init(inventory: CopilotInventory) {
        directories[inventory.request.source.path] = inventory.sourceStamp.identity
        if let url = inventory.request.destination {
            directories[url.path] = inventory.destinationStamp?.identity
        }
        for entry in inventory.entries where entry.isDirectory {
            directories[entry.url.path] = entry.stamp.identity
        }
    }

    private func parent(of url: URL) throws -> CopilotDirectory {
        var folder = url.deletingLastPathComponent()
        guard let expected = directories[folder.path],
              try CopilotInventoryScanner.validate(folder).identity == expected else { throw CopilotAnalysisError.stale }
        let directory = try CopilotDirectory(folder, expected: expected)
        while let identity = directories[folder.path] {
            guard try CopilotFileStamp(folder).identity == identity else { throw CopilotAnalysisError.stale }
            let next = folder.deletingLastPathComponent()
            if next.path == folder.path { break }
            folder = next
        }
        return directory
    }

    mutating func perform(_ action: PlannedWrite, beforePublish: (@Sendable (URL, URL) throws -> Void)?) throws {
        let change = action.change
        let target = try parent(of: change.target)
        try target.check()
        try PlanIO.requireFree(action.name, in: target)
        let expected: CopilotFileStamp
        if let file = action.file {
            let source = try parent(of: file.url)
            let input = PlanSource(entry: file, name: action.sourceName, parent: source)
            try input.check()
            if change.kind == .copy {
                expected = try PlanIO.stage(in: target, as: action.name, copying: input, beforePublish: beforePublish)
            } else {
                guard source.identity.device == target.identity.device else { throw PlanFailure.differentVolumes }
                try PlanIO.checkDestination(target)
                try input.checkEntry()
                try target.renameExclusively(input.name, from: source, as: action.name)
                expected = file.stamp
            }
        } else {
            guard change.kind == .createFolder else { throw PlanFailure.invalid }
            expected = try PlanIO.stage(in: target, as: action.name, copying: nil, beforePublish: beforePublish)
        }
        // The syscall succeeded. Any failure to confirm the result from this
        // point is uncertain, not a reason to retry or delete either name.
        guard let actual = try? CopilotFileStamp(change.target), actual.identity == expected.identity,
              actual.isDirectory == expected.isDirectory, actual.size == expected.size || actual.isDirectory,
              actual.isDirectory || actual.modified == expected.modified else { throw PlanFailure.uncertain }
        if actual.isDirectory { directories[change.target.path] = actual.identity }
        receipts[change.id] = actual
        completed.append(change)
    }

    private func verified(_ change: CopilotChange) -> Bool {
        guard let receipt = receipts[change.id], let actual = try? CopilotFileStamp(change.target),
              receipt.isDirectory ? receipt.identity == actual.identity : receipt == actual else { return false }
        if let source = change.source, change.kind != .copy { return POSIXFileSystem.isConfirmedAbsent(source) }
        return true
    }

    mutating func confirmLast() throws {
        if let last = completed.last, !verified(last) {
            completed.removeLast()
            throw PlanFailure.uncertain
        }
    }

    func report(_ plan: CopilotChangePlan, error: Error?) -> CopilotChangeReport {
        var done: [CopilotChange] = [], uncertain: [CopilotChange] = []
        for change in completed {
            if verified(change) { done.append(change) } else { uncertain.append(change) }
        }
        var pending = plan.changes.dropFirst(completed.count)
        if (error as? PlanFailure)?.needsReview == true, let current = pending.popFirst() { uncertain.append(current) }
        let message: String
        if error is CancellationError {
            message = String(localized: "Plan cancelled. Completed changes were kept.")
        } else if let error {
            message = error.localizedDescription
        } else if !uncertain.isEmpty {
            message = PlanFailure.uncertain.localizedDescription
        } else {
            message = String(localized: "Plan completed.")
        }
        return CopilotChangeReport(completed: done, pending: Array(pending), uncertain: uncertain, message: message)
    }
}

private struct PlanSource {
    let entry: CopilotInventoryEntry
    let name: String
    let parent: CopilotDirectory

    func check() throws {
        try parent.check()
        guard try CopilotInventoryScanner.validate(entry.url) == entry.stamp else { throw CopilotAnalysisError.stale }
        try checkEntry()
    }

    func checkEntry() throws {
        try Task.checkCancellation()
        var info = stat()
        guard fstatat(parent.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_flags & POSIXFileSystem.lockFlags == 0,
              try CopilotFileStamp(info) == entry.stamp else { throw CopilotAnalysisError.stale }
    }
}

private enum PlanIO {
    /// lstat alone would miss a new link to the same folder in an ancestor.
    static func checkDestination(_ folder: CopilotDirectory) throws {
        guard try CopilotInventoryScanner.validate(folder.url).identity == folder.identity else {
            throw CopilotAnalysisError.stale
        }
        try folder.check()
    }

    static func requireFree(_ name: String, in folder: CopilotDirectory) throws {
        var info = stat()
        guard fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw PlanFailure.occupied(name)
        }
    }

    /// Reserve an unpredictable sibling. Both publishing and any cleanup use
    /// the original descriptor. A substituted temporary entry is never removed.
    static func stage(in folder: CopilotDirectory, as name: String, copying source: PlanSource?,
                      beforePublish: (@Sendable (URL, URL) throws -> Void)?) throws -> CopilotFileStamp {
        let temp = ".sudocommander-plan-" + UUID().uuidString
        let path = folder.url.appendingPathComponent(temp).path
        let handle = folder.descriptor
        let descriptor: Int32
        if source == nil {
            guard mkdirat(handle, temp, 0o777) == 0 else { throw POSIXFileSystemError(code: errno, message: name) }
            descriptor = openat(handle, temp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw PlanFailure.temporary(path) }
        } else {
            descriptor = openat(handle, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXFileSystemError(code: errno, message: name) }
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let original = try? stamp(descriptor) else { throw PlanFailure.temporary(path) }
        func current() -> CopilotFileStamp? {
            var info = stat()
            guard fstatat(handle, temp, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return try? CopilotFileStamp(info)
        }
        // Hold the original inode even after closing the writer, including
        // while checking for a replacement at the temporary name.
        let pin = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        defer { if pin >= 0 { close(pin) } }
        do {
            guard pin >= 0 else { throw POSIXFileSystemError(code: errno, message: name) }
            if let source { try copy(source, to: output) }
            let ready = try stamp(descriptor)
            try output.close()
            try beforePublish?(folder.url.appendingPathComponent(temp, isDirectory: source == nil),
                               folder.url.appendingPathComponent(name, isDirectory: source == nil))
            try source?.check()
            try checkDestination(folder)
            guard current() == ready else { throw PlanFailure.temporary(path) }
            try folder.renameExclusively(temp, from: folder, as: name)
            return ready
        } catch {
            try? output.close()
            guard current()?.identity == original.identity,
                  unlinkat(handle, temp, original.isDirectory ? AT_REMOVEDIR : 0) == 0 else {
                throw PlanFailure.temporary(path)
            }
            throw error
        }
    }

    private static func stamp(_ descriptor: Int32) throws -> CopilotFileStamp {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CopilotAnalysisError.stale }
        return try CopilotFileStamp(info)
    }

    /// Keep a replaced source or a FIFO from redirecting or blocking the copy.
    /// Stream in bounded chunks and keep permissions, ACLs and quarantine.
    private static func copy(_ source: PlanSource, to output: FileHandle) throws {
        let descriptor = openat(source.parent.descriptor, source.name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXFileSystemError(code: errno, message: source.name) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        let original = source.entry.stamp
        guard try stamp(descriptor) == original else { throw CopilotAnalysisError.stale }
        var remaining = original.size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: Int(min(remaining, 1_048_576))), !data.isEmpty else {
                throw CopilotAnalysisError.stale
            }
            try output.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
        try Task.checkCancellation()
        guard try stamp(descriptor) == original else { throw CopilotAnalysisError.stale }
        guard fcopyfile(descriptor, output.fileDescriptor, nil, UInt32(COPYFILE_METADATA)) == 0 else {
            throw POSIXFileSystemError(code: errno, message: source.name)
        }
        try output.synchronize()
        guard try stamp(descriptor) == original, try stamp(output.fileDescriptor).size == original.size else {
            throw CopilotAnalysisError.stale
        }
    }
}
