import Foundation

// MARK: - Tab + sort persistence (extracted from PanelViewModel)
//
// Round-trips the per-panel tab set and the legacy per-panel sort through
// UserDefaults. The store is injectable; tests use their own suite. Tests
// freeze these rules:
// - An empty or corrupt payload yields one fallback tab.
// - `archive://` tabs are saved at the archive file's folder, because the
//   archive registry dies with the app. Stale ones in old payloads are
//   discarded on restore.
// - A persisted active-tab ID that no longer exists falls back to the first tab.
// - Restoring never checks synchronously whether a folder exists: local paths,
//   network mounts and removable volumes may block. The asynchronous directory
//   load validates the folders after launch.

/// Stores and restores a panel's tabs and legacy sort settings in `UserDefaults`.
struct PanelTabsPersistence {
    /// JSON payload of a panel's tab set, including the active tab.
    struct PersistedTabs: Codable {
        let activeTabID: FilePanelTab.ID
        let tabs: [FilePanelTab]
    }

    /// JSON payload of the legacy per-panel sort.
    struct PersistedSort: Codable {
        let sortKey: PanelSortKey
        let sortAscending: Bool
    }

    let defaults: UserDefaults

    /// Creates a persistence helper on the given store (tests inject their own suite).
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Saves the tab set and the active tab ID as JSON under `key`.
    ///
    /// `archive://` tabs are saved at the archive file's folder (see `durableTabs(_:)`).
    /// An encoding failure is ignored silently; the previous value stays.
    ///
    /// - Parameters:
    ///   - activeTabID: The ID of the currently selected tab.
    ///   - tabs: All tabs of the panel, in display order.
    ///   - key: The `UserDefaults` key of the panel.
    func persistTabs(activeTabID: FilePanelTab.ID, tabs: [FilePanelTab], key: String) {
        let payload = PersistedTabs(activeTabID: activeTabID, tabs: Self.durableTabs(tabs))
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: key)
        }
    }

    /// Replaces `archive://` tabs with the archive file's folder.
    ///
    /// The archive registry does not survive a restart. A restored archive tab would show a
    /// dead, empty panel, so the tab keeps the archive's folder, the closest durable location.
    /// A tab whose archive was never mounted is dropped, because no file can be resolved for it.
    ///
    /// - Parameter tabs: The panel's tabs as shown.
    /// - Returns: The tabs to persist, in the same order.
    static func durableTabs(_ tabs: [FilePanelTab]) -> [FilePanelTab] {
        tabs.compactMap { tab in
            guard ArchiveLocation.isArchive(tab.url) else { return tab }
            guard let fileURL = ArchiveLocation.fileURL(for: tab.url) else { return nil }
            var durable = tab
            durable.url = fileURL.deletingLastPathComponent()
            return durable
        }
    }

    /// Restores the tab set saved under `key`, without checking that the folders still exist.
    ///
    /// Stale `archive://` tabs are dropped.
    ///
    /// - Parameters:
    ///   - key: The `UserDefaults` key of the panel.
    ///   - fallbackURL: The folder for the single tab used when nothing usable is stored.
    /// - Returns: The restored tabs; never empty.
    func restoreTabs(for key: String, fallbackURL: URL) -> [FilePanelTab] {
        guard let data = defaults.data(forKey: key),
              let payload = try? JSONDecoder().decode(PersistedTabs.self, from: data),
              !payload.tabs.isEmpty else {
            return [FilePanelTab(url: fallbackURL)]
        }
        // No existence check here: see the restore rules at the top of the file.
        let kept = payload.tabs.filter {
            // Discard stale archive:// tabs (the registry doesn't survive a restart).
            !ArchiveLocation.isArchive($0.url)
        }
        return kept.isEmpty ? [FilePanelTab(url: fallbackURL)] : kept
    }

    /// Restores the active tab ID saved under `key`.
    ///
    /// - Parameters:
    ///   - key: The `UserDefaults` key of the panel.
    ///   - tabs: The already restored tabs; must not be empty.
    /// - Returns: The stored ID if it is one of `tabs`, otherwise the ID of the first tab.
    func restoreActiveTabID(for key: String, tabs: [FilePanelTab]) -> FilePanelTab.ID {
        guard let data = defaults.data(forKey: key),
              let payload = try? JSONDecoder().decode(PersistedTabs.self, from: data),
              tabs.contains(where: { $0.id == payload.activeTabID }) else {
            return tabs[0].id
        }
        return payload.activeTabID
    }

    /// Saves the legacy per-panel sort as JSON under `key`; an encoding failure is ignored.
    ///
    /// The app no longer writes this value: `PanelViewModel.init` migrates it into the tabs
    /// and removes it. Tests use this method to seed the legacy value.
    func persistSort(sortKey: PanelSortKey, sortAscending: Bool, key: String) {
        let payload = PersistedSort(sortKey: sortKey, sortAscending: sortAscending)
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: key)
        }
    }

    /// Restores the sort saved under `key`.
    ///
    /// - Returns: The stored sort, or `nil` if nothing is stored or the payload cannot be decoded.
    func restoreSort(for key: String) -> PersistedSort? {
        guard let data = defaults.data(forKey: key),
              let payload = try? JSONDecoder().decode(PersistedSort.self, from: data) else {
            return nil
        }
        return payload
    }
}
