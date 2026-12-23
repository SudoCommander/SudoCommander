import Foundation

/// Decides whether a volume has a Trash — for overwrite, F8 and the conflict dialog alike.
///
/// The system's own answer, `url(for: .trashDirectory, …, create: false)`,
/// is not enough: it fails on a volume that never had a Trash folder (a new
/// external SSD, a fresh disk image), and on some mounts even after
/// `.Trashes/<uid>` exists. `trashItem` creates that folder on demand, as the
/// Finder does. A local, writable volume therefore counts as having a Trash.
/// Network volumes keep the system's answer: without a Trash folder they
/// stay on the confirmed permanent-delete path.
enum TrashAvailability {
    /// Whether items on the volume of `url` can go to the Trash.
    ///
    /// - Parameters:
    ///   - url: Any entry on the volume; non-file URLs have no Trash.
    ///   - fileManager: Asks for the Trash folder.
    /// - Returns: `true` if the system names a Trash folder, or if the volume
    ///   is local and writable.
    static func volumeHasTrash(for url: URL, fileManager: FileManager = .default) -> Bool {
        guard url.isFileURL else { return false }
        let trashFolderFound = (try? fileManager.url(for: .trashDirectory, in: .userDomainMask,
                                                     appropriateFor: url, create: false)) != nil
        if trashFolderFound { return true }
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
        return decide(trashFolderFound: false, volumeIsLocal: values?.volumeIsLocal,
                      volumeIsReadOnly: values?.volumeIsReadOnly)
    }

    /// The rule behind ``volumeHasTrash(for:fileManager:)``, free of file-system access.
    ///
    /// - Parameters:
    ///   - trashFolderFound: Whether the system named a Trash folder for the volume.
    ///   - volumeIsLocal: Whether the volume is local; `nil` if unknown.
    ///   - volumeIsReadOnly: Whether the volume is read-only; `nil` if unknown.
    /// - Returns: `true` for a found Trash folder or a volume known to be local
    ///   and writable; unknown values count as "no Trash".
    static func decide(trashFolderFound: Bool, volumeIsLocal: Bool?, volumeIsReadOnly: Bool?) -> Bool {
        trashFolderFound || (volumeIsLocal == true && volumeIsReadOnly == false)
    }
}
