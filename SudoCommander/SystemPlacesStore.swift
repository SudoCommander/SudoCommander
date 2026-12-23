import Foundation
import AppKit

// MARK: - System places (quick locations, mounted volumes, cloud folders, SSH hosts)

/// One location in the Places menu, with its display name and SF Symbol icon name.
struct PlaceEntry: Identifiable {
    let name: String
    let icon: String
    let url: URL
    /// Whether the volume can be ejected: network drives and external local drives.
    ///
    /// Gives the entry an Open/Eject submenu in the Places menu.
    var canEject: Bool = false
    var id: String { url.absoluteString }
}

/// A titled section of the Places menu (for example "Drives" or "Cloud").
struct PlaceGroup: Identifiable {
    let title: String
    let entries: [PlaceEntry]
    var id: String { title }
}

/// Caches the entries of the per-panel Places menu: quick locations, mounted volumes,
/// cloud folders and SSH hosts.
///
/// The file system enumeration runs off the main thread, so opening the menu never
/// blocks on I/O. The cache refreshes on launch, whenever a volume is mounted,
/// unmounted or renamed, and after an SMB connect or an eject. The SSH hosts come
/// from `~/.ssh/config`; an edit there shows up only at the next refresh.
final class SystemPlacesStore: ObservableObject {
    @Published private(set) var groups: [PlaceGroup] = []
    private var observers: [NSObjectProtocol] = []
    private var refreshGeneration: UInt64 = 0
    private let refreshQueue = DispatchQueue(label: "SudoCommander.SystemPlacesStore", qos: .utility)

    /// Creates the store and subscribes to volume mount, unmount and rename notifications.
    ///
    /// - Parameter refreshOnInit: Whether to start the first background refresh immediately.
    init(refreshOnInit: Bool = true) {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification,
                     NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            }
            observers.append(token)
        }
        if refreshOnInit { refresh() }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
    }

    /// Recomputes all place groups on a serial background queue and publishes only the latest generation on main.
    func refresh() {
        let enqueue = { [weak self] in
            guard let self else { return }
            self.refreshGeneration &+= 1
            let generation = self.refreshGeneration
            self.refreshQueue.async {
                let groups = Self.computeGroups()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.refreshGeneration == generation else { return }
                    self.groups = groups
                }
            }
        }
        if Thread.isMainThread {
            enqueue()
        } else {
            DispatchQueue.main.async(execute: enqueue)
        }
    }

    private static func computeGroups() -> [PlaceGroup] {
        let volumes = volumeEntries()
        return [
            PlaceGroup(title: String(localized: "Quick Locations"), entries: quickLocations()),
            PlaceGroup(title: String(localized: "Drives"), entries: volumes.local),
            PlaceGroup(title: String(localized: "Network Drives"), entries: volumes.network),
            PlaceGroup(title: String(localized: "Cloud"), entries: cloudLocations()),
            PlaceGroup(title: String(localized: "Server (SSH)"), entries: sshHosts())
        ].filter { !$0.entries.isEmpty }
    }

    /// Returns the host aliases from `~/.ssh/config` as Places entries.
    ///
    /// Each URL is an `sftp://` address with an empty path; the click handler
    /// resolves the home folder on connect.
    private static func sshHosts() -> [PlaceEntry] {
        SSHConfigParser.hostAliases().compactMap { alias in
            guard let url = RemoteLocation.url(host: alias, path: "") else { return nil }
            return PlaceEntry(name: alias, icon: "network", url: url)
        }
    }

    private static func quickLocations() -> [PlaceEntry] {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        var result = [PlaceEntry(name: String(localized: "Home Folder"), icon: "house", url: home)]
        let candidates: [(String, String, URL)] = [
            (String(localized: "Desktop"), "menubar.dock.rectangle", home.appendingPathComponent("Desktop")),
            (String(localized: "Documents"), "doc", home.appendingPathComponent("Documents")),
            (String(localized: "Downloads"), "arrow.down.circle", home.appendingPathComponent("Downloads")),
            (String(localized: "Applications"), "square.grid.2x2", URL(fileURLWithPath: "/Applications"))
        ]
        for (name, icon, url) in candidates where fileManager.fileExists(atPath: url.path) {
            result.append(PlaceEntry(name: name, icon: icon, url: url))
        }
        return result
    }

    /// Returns the mounted volumes, split into local disks and network volumes (SMB, AFP, NFS …).
    ///
    /// Network volumes are always ejectable; local ones when `canEjectLocalVolume` allows it.
    private static func volumeEntries() -> (local: [PlaceEntry], network: [PlaceEntry]) {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeLocalizedNameKey, .volumeIsRemovableKey,
            .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsBrowsableKey,
            .volumeIsEjectableKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return ([], [])
        }
        var local: [PlaceEntry] = []
        var network: [PlaceEntry] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            // Skip volumes the system marks as not user-browsable.
            if values?.volumeIsBrowsable == false { continue }
            let name = values?.volumeLocalizedName ?? values?.volumeName ?? url.lastPathComponent
            // The flags are optional; an unknown volume counts as local.
            let isLocal = values?.volumeIsLocal ?? true
            if !isLocal {
                network.append(PlaceEntry(name: name, icon: "externaldrive.badge.wifi",
                                          url: url, canEject: true))
            } else {
                let isRemovable = values?.volumeIsRemovable ?? false
                let isInternal = values?.volumeIsInternal ?? false
                let isEjectable = values?.volumeIsEjectable ?? false
                let isExternal = isRemovable || isEjectable || !isInternal
                let icon = isExternal ? "externaldrive" : "internaldrive"
                // External SSDs and USB sticks are ejectable; the boot volume and
                // fixed internal volumes are not (see canEjectLocalVolume).
                let ejectable = Self.canEjectLocalVolume(
                    isRemovable: isRemovable,
                    isInternal: isInternal,
                    isEjectable: isEjectable,
                    isRoot: url.standardizedFileURL.path == "/"
                )
                local.append(PlaceEntry(name: name, icon: icon, url: url, canEject: ejectable))
            }
        }
        let byName: ([PlaceEntry]) -> [PlaceEntry] = {
            $0.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return (byName(local), byName(network))
    }

    /// Decides whether a local volume gets the eject entry.
    ///
    /// A volume counts as external when it is removable, ejectable or not internal:
    /// external SSDs often report removable = false, but internal = false. The root
    /// volume is never ejectable. Static and pure, so it is unit-testable.
    static func canEjectLocalVolume(
        isRemovable: Bool,
        isInternal: Bool,
        isEjectable: Bool,
        isRoot: Bool
    ) -> Bool {
        guard !isRoot else { return false }
        return isRemovable || isEjectable || !isInternal
    }

    private static func cloudLocations() -> [PlaceEntry] {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        var entries: [PlaceEntry] = []

        let iCloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if fileManager.fileExists(atPath: iCloud.path) {
            entries.append(PlaceEntry(name: String(localized: "iCloud Drive"), icon: "icloud", url: iCloud))
        }

        let cloudStorage = home.appendingPathComponent("Library/CloudStorage")
        if let items = try? fileManager.contentsOfDirectory(
            at: cloudStorage,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in items {
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isDirectory else { continue }
                // Folder names look like "GoogleDrive-name@host" — keep the provider part.
                let raw = item.lastPathComponent
                let name = raw.firstIndex(of: "-").map { String(raw[..<$0]) } ?? raw
                entries.append(PlaceEntry(name: name, icon: "cloud", url: item))
            }
        }
        return entries.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
