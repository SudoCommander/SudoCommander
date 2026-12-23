import Foundation
import CoreTransferable
import UniformTypeIdentifiers

/// Column by which a panel's file list is sorted.
enum PanelSortKey: String, Codable {
    case name
    case size
    case modificationDate
    case fileType
}

/// A browser-style tab of a panel: its folder plus the sorting remembered for it.
struct FilePanelTab: Identifiable, Hashable, Codable {
    let id: UUID
    var url: URL
    /// Per-tab remembered sorting (Name/Size/Modified/Type + direction).
    var sortKey: PanelSortKey = .name
    var sortAscending: Bool = true

    var title: String {
        // At an archive's root the URL's own last component is just "/" — show
        // the archive file's name instead. Deeper levels show the folder name,
        // like every other location.
        if ArchiveLocation.isArchive(url), ArchiveLocation.internalPath(for: url).isEmpty,
           let fileURL = ArchiveLocation.fileURL(for: url) {
            return fileURL.lastPathComponent
        }
        let name = url.lastPathComponent
        return name.isEmpty ? url.path : name
    }

    /// Creates a tab for a folder, sorted by name ascending unless specified otherwise.
    init(id: UUID = UUID(), url: URL,
         sortKey: PanelSortKey = .name, sortAscending: Bool = true) {
        self.id = id
        self.url = url
        self.sortKey = sortKey
        self.sortAscending = sortAscending
    }

    func dragProvider(in panelID: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.register(PanelTabTransfer(panelID: panelID, tabID: id))
        return provider
    }

    // Backward-compatible: old persisted tabs have no sort fields. Without the
    // fallback the whole tab restore would fail, and the tabs would be lost.
    private enum CodingKeys: String, CodingKey { case id, url, sortKey, sortAscending }
    /// Decodes a persisted tab; missing sort fields fall back to name ascending.
    ///
    /// - Throws: `DecodingError` if `id` or `url` is missing, or if any present value has the wrong type.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        url = try c.decode(URL.self, forKey: .url)
        sortKey = try c.decodeIfPresent(PanelSortKey.self, forKey: .sortKey) ?? .name
        sortAscending = try c.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? true
    }
}

/// An in-process tab drag. It has no text representation and carries no filesystem paths.
struct PanelTabTransfer: Codable, Transferable {
    let panelID: UUID
    let tabID: UUID
    static let contentType = UTType(exportedAs: "io.github.sudocommander.tab-reorder", conformingTo: .data)

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType).visibility(.ownProcess)
    }

    /// A hover or a cancelled drag never calls this method; only a committed, typed drop reorders.
    @MainActor
    static func apply(_ dropped: [Self], to panel: PanelViewModel, before target: FilePanelTab.ID?) -> Bool {
        guard dropped.count == 1, let source = dropped.first, source.panelID == panel.tabDragScope,
              panel.tabs.contains(where: { $0.id == source.tabID }) else { return false }
        if let target {
            guard panel.tabs.contains(where: { $0.id == target }) else { return false }
            panel.moveTab(source.tabID, before: target)
        } else {
            panel.moveTabToEnd(source.tabID)
        }
        return true
    }
}
