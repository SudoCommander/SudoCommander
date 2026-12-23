// The registry of virtual archive:// locations; kept apart from
// FileOperationService.swift.
import Foundation

/// Virtual archive locations as `archive://<id>/<internal-path>` URLs, analogous to `RemoteLocation`.
///
/// A registry maps the short `<id>` (the URL host) to the real archive file and
/// its cached entry list. So the usual URL arithmetic
/// (`appendingPathComponent`, `deletingLastPathComponent`) keeps working inside
/// an archive. The registry lives in memory and is not synchronized: use it from
/// the main actor only.
///
/// Only the entry lists are evicted. The id → archive-file mapping stays, so a
/// view or history entry whose listing was evicted can re-read the archive
/// (`PanelViewModel.loadArchiveItems`) and still leave it via "..".
enum ArchiveLocation {
    static let scheme = "archive"

    private static var entryCache: [String: [ArchiveEntry]] = [:]
    private static var fileURLs: [String: URL] = [:]
    private static var idForPath: [String: String] = [:]
    private static var counter = 0
    /// The mounted ids, least recently mounted first; eviction starts at the front.
    private static var order: [String] = []
    /// The maximum number of cached entry lists, against unbounded memory growth.
    ///
    /// Mounts are rare; 32 is generous.
    private static let maxMounted = 32

    /// Returns whether `url` uses the virtual `archive://` scheme.
    static func isArchive(_ url: URL) -> Bool { url.scheme == scheme }

    /// Registers an archive (idempotent per path) and returns the root URL
    /// `archive://<id>/`.
    ///
    /// Main actor only (see ``ArchiveLocation``). Mounting again refreshes the entry
    /// list and moves the id to the end of the eviction order.
    ///
    /// - Parameters:
    ///   - fileURL: The real archive file on disk.
    ///   - entries: The already listed archive entries to cache for navigation.
    /// - Returns: The root URL of the mounted archive, `archive://<id>/`.
    static func mount(fileURL: URL, entries: [ArchiveEntry]) -> URL {
        let key = fileURL.standardizedFileURL.path
        let id: String
        if let existing = idForPath[key] {
            id = existing
            order.removeAll { $0 == id }
        } else {
            counter += 1
            id = "a\(counter)"
            idForPath[key] = id
        }
        fileURLs[id] = fileURL
        entryCache[id] = entries
        order.append(id)
        // Beyond the limit, evict the entry lists of the least recently mounted ids.
        while order.count > maxMounted {
            entryCache.removeValue(forKey: order.removeFirst())
        }
        return rootURL(id: id)
    }

    /// Returns the root URL `archive://<id>/` of the archive that `url` points into.
    ///
    /// - Returns: The root URL, or `nil` if `url` is not an archive URL.
    static func rootURL(for url: URL) -> URL? {
        guard isArchive(url), let id = url.host else { return nil }
        return rootURL(id: id)
    }

    private static func rootURL(id: String) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = id
        comps.path = "/"
        return comps.url ?? URL(string: "archive://\(id)/")!
    }

    /// Resolves an `archive://` URL to the real archive file it was mounted from.
    ///
    /// - Returns: The archive file URL, or `nil` if `url` is not an archive URL or
    ///   its id was never mounted. Survives eviction of the entry list.
    static func fileURL(for url: URL) -> URL? {
        guard isArchive(url), let id = url.host else { return nil }
        return fileURLs[id]
    }

    /// Returns the cached entry list of the archive that `url` points into.
    ///
    /// - Returns: The entries, or `nil` when the archive was never mounted or its listing was evicted.
    static func entries(for url: URL) -> [ArchiveEntry]? {
        guard isArchive(url), let id = url.host else { return nil }
        return entryCache[id]
    }

    /// Returns the path inside the archive without a leading "/" (root = "").
    static func internalPath(for url: URL) -> String {
        String(url.path.drop(while: { $0 == "/" }))
    }

    /// Returns the path shown for an archive location in the status bar, the path editor and
    /// "Copy Current Path".
    ///
    /// It is the archive file's path with the internal path appended, e.g.
    /// "/Users/me/Projects/Team Offsite.zip/photos". Like "host:/path" for remote locations,
    /// this is a display form, not a folder on disk.
    ///
    /// - Returns: The display path, or `nil` if `url` is not an archive URL or its id was never
    ///   mounted (callers then fall back to `url.path`).
    static func displayPath(for url: URL) -> String? {
        guard let fileURL = fileURL(for: url) else { return nil }
        let inside = internalPath(for: url)
        return inside.isEmpty ? fileURL.path : fileURL.path + "/" + inside
    }
}
