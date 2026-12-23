// Byte-exact names for created and renamed entries, and the
// locks and ACLs of staged copies.
import Foundation

/// Creates and renames entries with the exact bytes of a name.
///
/// Foundation decomposes file names: even `URL(fileURLWithPath:)` turns
/// "Ä" (U+00C4) into "A" + U+0308, and `FileManager` writes that form. APFS
/// stores the bytes it is given and finds the entry under either form, but
/// byte-exact tools (`diff -r`, rsync, git) see a different name. Names
/// therefore travel as `String`s, which keep their scalars, and reach the
/// syscalls here without passing through a URL: `rename`, `mkdir`, `open` and
/// `symlink` get `parent` (any form; lookups are normalization-insensitive on
/// APFS and HFS+) plus the exact `name`. Other lookups of existing entries stay
/// with `FileManager`; this enum only reads stored names (`readdir`) and checks
/// entries with `lstat`.
///
/// A volume that does not find the entry under Foundation's decomposed
/// spelling (a normalization-sensitive SMB server) gets that spelling
/// instead, right after the entry is created. The engine's later accesses
/// through URLs must keep working. APFS, HFS+ and exFAT find both.
///
/// The enum also lifts and restores the locks and ACLs of staged copies
/// (`publishStaged(_:in:as:rename:)`, `makeRemovable(_:)`) and words `errno`
/// values for the user (`reason(for:)`).
enum POSIXFileSystem {
    /// The name of the entry at `url` as stored on disk.
    ///
    /// If the entry is not found, the URL's own component, in the URL's form.
    static func storedName(of url: URL) -> String {
        storedNames(in: url.deletingLastPathComponent())[url.lastPathComponent] ?? url.lastPathComponent
    }

    /// The names of all entries of `folder` as stored, keyed by name.
    ///
    /// Swift compares and hashes strings by canonical equivalence, so a key in
    /// either form finds the stored form. A folder that cannot be read gives an
    /// empty dictionary.
    static func storedNames(in folder: URL) -> [String: String] {
        storedNameListing(in: folder).names
    }

    /// The stored names of `folder` and those that occur there in two Unicode forms.
    ///
    /// A folder that cannot be read gives an empty listing.
    static func storedNameListing(in folder: URL) -> StoredNameListing {
        guard let directory = folder.withUnsafeFileSystemRepresentation({ $0.flatMap { opendir($0) } }) else {
            return StoredNameListing(storedNames: [])
        }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return StoredNameListing(storedNames: names)
    }

    /// Returns `name` in the Unicode form of `reference`.
    ///
    /// A copy of a precomposed "Ä.txt" gets a precomposed "Ä copy.txt"; a
    /// decomposed source keeps decomposed names. A name canonically equal to
    /// `reference` returns `reference` itself. A reference in neither form
    /// leaves `name` unchanged.
    static func name(_ name: String, like reference: String) -> String {
        if name == reference { return reference }
        let scalars = Array(reference.unicodeScalars)
        if scalars == Array(reference.precomposedStringWithCanonicalMapping.unicodeScalars) {
            return name.precomposedStringWithCanonicalMapping
        }
        if scalars == Array(reference.decomposedStringWithCanonicalMapping.unicodeScalars) {
            return name.decomposedStringWithCanonicalMapping
        }
        return name
    }

    /// The path of `name` inside `parent` with the name's own bytes.
    static func path(in parent: URL, name: String) -> String {
        let parentPath = parent.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? parent.path
        return parentPath.hasSuffix("/") ? parentPath + name : parentPath + "/" + name
    }

    /// Renames `source` to `name` inside `parent` on the same volume.
    ///
    /// Without `replacing` the call fails when the destination exists
    /// (`RENAME_EXCL`), like `FileManager.moveItem`.
    ///
    /// - Throws: ``POSIXFileSystemError`` with the `errno` of the failed rename
    ///   (e.g. EEXIST, or EXDEV across volumes).
    static func rename(_ source: URL, toParent parent: URL, name: String, replacing: Bool = false) throws {
        let destination = path(in: parent, name: name)
        let result: Int32 = source.withUnsafeFileSystemRepresentation { from in
            guard let from else {
                errno = ENOENT
                return -1
            }
            return destination.withCString { to in
                if replacing { return Darwin.rename(from, to) }
                let exclusive = renamex_np(from, to, UInt32(RENAME_EXCL))
                guard exclusive != 0, errno == ENOTSUP || errno == EINVAL else { return exclusive }
                return renameExclusiveFallback(from: from, to: to)
            }
        }
        guard result == 0 else {
            throw error(errno, String(localized:
                "“\(source.lastPathComponent)” could not be renamed to “\(name)”"))
        }
        settleSpelling(in: parent, name: name)
    }

    /// Exclusive rename on volumes without `RENAME_EXCL`.
    ///
    /// exFAT, FAT, SMB, NFS and FUSE answer `RENAME_EXCL` with ENOTSUP or EINVAL.
    /// A file or link then reserves the destination name atomically
    /// (`O_CREAT | O_EXCL`) and is renamed over its own reservation. A directory
    /// cannot be renamed over a file, so it keeps the check-then-rename that
    /// `FileManager` does (a window of microseconds, directories only).
    ///
    /// - Returns: 0 on success; otherwise -1 with `errno` set.
    private static func renameExclusiveFallback(from: UnsafePointer<CChar>, to: UnsafePointer<CChar>) -> Int32 {
        var info = stat()
        guard lstat(from, &info) == 0 else { return -1 }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            if lstat(to, &info) == 0 {
                errno = EEXIST
                return -1
            }
            return Darwin.rename(from, to)
        }
        let reservation = open(to, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard reservation >= 0 else { return -1 }
        close(reservation)
        let result = Darwin.rename(from, to)
        if result != 0 {
            let failure = errno
            unlink(to)
            errno = failure
        }
        return result
    }

    /// Creates the folder `name` in `parent`, without intermediate folders.
    ///
    /// The mode is 0777 minus the umask, as with `FileManager`.
    ///
    /// - Throws: ``POSIXFileSystemError`` with the `errno` of `mkdir` (e.g. EEXIST,
    ///   or ENOENT for a missing parent).
    static func createDirectory(in parent: URL, name: String) throws {
        guard path(in: parent, name: name).withCString({ mkdir($0, 0o777) }) == 0 else {
            throw error(errno, String(localized: "The folder “\(name)” could not be created"))
        }
        settleSpelling(in: parent, name: name)
    }

    /// Creates the file `name` in `parent` and writes `contents`; an existing entry makes it fail.
    ///
    /// The mode is 0666 minus the umask. An empty file is created under its
    /// name directly. Content is written into a hidden sibling of the app's own
    /// first, which then gets the name with an exclusive rename: the name never
    /// shows an incomplete file, and a failure removes only the sibling, never
    /// an entry under `name` that another program may have put there meanwhile.
    ///
    /// - Parameters:
    ///   - parent: The folder to create the file in.
    ///   - name: The file's name with its own bytes.
    ///   - contents: The bytes to write; empty creates an empty file.
    ///   - write: Writes `contents` to the new file; tests inject a failure.
    /// - Throws: ``POSIXFileSystemError`` if the file cannot be created (e.g.
    ///   EEXIST, also when the name was taken while the content was written);
    ///   errors of writing or closing the file are rethrown.
    static func createFile(
        in parent: URL, name: String, contents: Data = Data(),
        write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    ) throws {
        let failure = String(localized: "The file “\(name)” could not be created")
        let entryName = contents.isEmpty ? name : FileOperationService.temporarySiblingName(for: name)
        let descriptor = path(in: parent, name: entryName).withCString { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o666) }
        guard descriptor >= 0 else { throw error(errno, failure) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        settleSpelling(in: parent, name: entryName)
        guard !contents.isEmpty else {
            try handle.close()
            return
        }
        let staged = parent.appendingPathComponent(entryName)
        do {
            try write(handle, contents)
            try handle.close()
            try rename(staged, toParent: parent, name: name)
        } catch let writeOrPublishError {
            try? handle.close()
            // The sibling carries the app's own name: removing it touches no one else's file.
            _ = staged.withUnsafeFileSystemRepresentation { $0.map { unlink($0) } }
            if let refused = writeOrPublishError as? POSIXFileSystemError { throw error(refused.code, failure) }
            throw writeOrPublishError
        }
    }

    /// Creates the symbolic link `name` in `parent`, pointing to `destination`.
    ///
    /// `destination` is a path, kept verbatim: a relative target stays relative.
    ///
    /// - Throws: ``POSIXFileSystemError`` with the `errno` of `symlink` (e.g. EEXIST).
    static func createSymbolicLink(in parent: URL, name: String, destination: String) throws {
        let result = destination.withCString { target in
            path(in: parent, name: name).withCString { link in symlink(target, link) }
        }
        guard result == 0 else {
            throw error(errno, String(localized: "The link “\(name)” could not be created"))
        }
        settleSpelling(in: parent, name: name)
    }

    /// Gives the link at `link` the access and modification times of the link at `source`.
    ///
    /// The times are those of the links themselves, not of their targets.
    /// `copyfile` with `COPYFILE_NOFOLLOW` leaves a new link to an existing file
    /// at its creation time, so the times are set directly. Failures are ignored.
    static func copyLinkTimes(from source: String, to link: String) {
        var info = stat()
        guard lstat(source, &info) == 0 else { return }
        var times = [info.st_atimespec, info.st_mtimespec]
        _ = utimensat(AT_FDCWD, link, &times, AT_SYMLINK_NOFOLLOW)
    }

    /// Keeps Foundation's accesses working on a normalization-sensitive volume.
    ///
    /// When the entry just created under `name` is not found under the
    /// decomposed spelling, it is renamed to that spelling (the form
    /// `FileManager` would have written). A no-op where both spellings resolve
    /// to the entry (APFS, HFS+, exFAT) and for names without combining
    /// sequences.
    private static func settleSpelling(in parent: URL, name: String) {
        let decomposed = name.decomposedStringWithCanonicalMapping
        guard !name.unicodeScalars.elementsEqual(decomposed.unicodeScalars) else { return }
        var viaDecomposed = stat()
        guard path(in: parent, name: decomposed).withCString({ lstat($0, &viaDecomposed) }) != 0,
              errno == ENOENT else { return }
        _ = path(in: parent, name: name).withCString { exact in
            path(in: parent, name: decomposed).withCString { Darwin.rename(exact, $0) }
        }
    }

    // MARK: - Locks of staged copies

    /// The flags that make renaming or removing an entry fail with EPERM.
    ///
    /// They are the Finder's "Locked" (UF_IMMUTABLE) and append-only
    /// (UF_APPEND). `copyfile` copies them onto a staged copy. Only the owner's
    /// flags count: the system counterparts can be set and cleared by root
    /// alone, so a copy the app makes cannot carry them.
    static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Sets the BSD flags of the entry at `url` itself; a link is not followed.
    ///
    /// - Returns: Whether the flags were set.
    @discardableResult
    static func setFlags(_ flags: UInt32, at url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in path.map { lchflags($0, flags) == 0 } ?? false }
    }

    /// Lifts the lock flags of the entry at `url` itself; a link is not followed.
    ///
    /// - Returns: The entry's flags from before, to be set again later; `nil`
    ///   when it carries no lock flags or they could not be cleared.
    static func liftLock(at url: URL) -> UInt32? {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in path.map { lstat($0, &info) == 0 } ?? false }
        guard found, info.st_flags & lockFlags != 0,
              setFlags(info.st_flags & ~lockFlags, at: url) else { return nil }
        return info.st_flags
    }

    // MARK: - Access control lists of staged copies

    /// Lifts the delete denials of the extended ACL of the entry at `url` and returns the ACL from before.
    ///
    /// A link is not followed; ``setACL(_:at:)`` puts the returned ACL back. A
    /// delete denial is the `delete` or `delete_child` permission of a deny
    /// entry. `copyfile` copies ACLs, and the one macOS puts on ~/Documents,
    /// ~/Desktop and ~/Downloads ("group:everyone deny delete") makes renaming a
    /// staged copy of such a folder fail with EACCES. Only the delete permissions
    /// of deny entries are lifted; every other entry (a read denial, say) keeps
    /// protecting the copy meanwhile. Lift a lock first (``liftLock(at:)``): a
    /// locked entry's ACL cannot change.
    ///
    /// - Returns: The ACL from before; `nil` when it denies no deleting (or the
    ///   entry or volume has no ACL) or it could not be lifted.
    static func liftACL(at url: URL) -> acl_t? {
        url.withUnsafeFileSystemRepresentation { path -> acl_t? in
            guard let path, let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
            guard let lifted = withoutDeleteDenials(acl) else {
                acl_free(UnsafeMutableRawPointer(acl))
                return nil
            }
            defer { acl_free(UnsafeMutableRawPointer(lifted)) }
            guard acl_set_link_np(path, ACL_TYPE_EXTENDED, lifted) == 0 else {
                acl_free(UnsafeMutableRawPointer(acl))
                return nil
            }
            return acl
        }
    }

    /// Puts `acl` back on the entry at `url` itself and frees it.
    ///
    /// - Returns: Whether the ACL was set.
    @discardableResult
    static func setACL(_ acl: acl_t, at url: URL) -> Bool {
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return url.withUnsafeFileSystemRepresentation { path in
            path.map { acl_set_link_np($0, ACL_TYPE_EXTENDED, acl) == 0 } ?? false
        }
    }

    /// A copy of `acl` whose deny entries no longer deny deleting the entry or
    /// its children; every other entry and permission is kept.
    ///
    /// - Returns: The copy, to be freed by the caller; `nil` when `acl` denies
    ///   no deleting or the copy failed.
    private static func withoutDeleteDenials(_ acl: acl_t) -> acl_t? {
        guard let copy = acl_dup(acl) else { return nil }
        var changed = false
        var entryID = Int32(truncatingIfNeeded: ACL_FIRST_ENTRY.rawValue)
        var entry: acl_entry_t?
        while acl_get_entry(copy, entryID, &entry) == 0, let current = entry {
            entryID = Int32(truncatingIfNeeded: ACL_NEXT_ENTRY.rawValue)
            var tag = ACL_UNDEFINED_TAG
            var permset: acl_permset_t?
            guard acl_get_tag_type(current, &tag) == 0, tag == ACL_EXTENDED_DENY,
                  acl_get_permset(current, &permset) == 0, let permset else { continue }
            for perm in [ACL_DELETE, ACL_DELETE_CHILD] where acl_get_perm_np(permset, perm) == 1 {
                _ = acl_delete_perm(permset, perm)
                changed = true
            }
            _ = acl_set_permset(current, permset)
        }
        guard changed else {
            acl_free(UnsafeMutableRawPointer(copy))
            return nil
        }
        return copy
    }

    /// Removes the delete denials from the ACL at `path` itself, without keeping the old ACL.
    private static func dropDeleteDenials(_ path: UnsafePointer<CChar>) {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let lifted = withoutDeleteDenials(acl) else { return }
        defer { acl_free(UnsafeMutableRawPointer(lifted)) }
        _ = acl_set_link_np(path, ACL_TYPE_EXTENDED, lifted)
    }

    /// Makes the tree at `url` removable by its owner, without following links.
    ///
    /// It lifts the lock flags and the ACL's delete denials of every entry and
    /// gives every folder u+rwx. `FileManager.removeItem` does none of it, so a
    /// staged copy of a read-only (0555) folder, of a locked entry or of a
    /// folder with "deny delete" could not be removed. Other ACL entries stay,
    /// so a copy that remains anyway keeps its read denials. Only for the
    /// engine's own staged copies.
    static func makeRemovable(_ url: URL) {
        var info = stat()
        let isFolder = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path, lstat(path, &info) == 0 else { return false }
            if info.st_flags & lockFlags != 0 { _ = lchflags(path, info.st_flags & ~lockFlags) }
            dropDeleteDenials(path)
            guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
            _ = lchmod(path, (info.st_mode & 0o7777) | S_IRWXU)
            return true
        }
        guard isFolder else { return }
        for child in (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] {
            makeRemovable(child)
        }
    }

    /// Whether nothing is at `url`: `lstat` says ENOENT or ENOTDIR.
    ///
    /// Any other failure ("no permission", an I/O error) does not count as
    /// absent, so a staged copy that cannot be checked is still reported.
    /// Shared by the copy engine and the directory synchronizer.
    static func isConfirmedAbsent(_ url: URL) -> Bool {
        let failure: Int32? = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return ENOENT }
            var info = stat()
            return lstat(path, &info) == 0 ? nil : errno
        }
        return failure == ENOENT || failure == ENOTDIR
    }

    /// Renames the staged copy `temp` to `name` in `parent`, keeping the protection it inherited.
    ///
    /// A copy inherits its source's protection, and a protected entry cannot be
    /// renamed. The lock flags (`lockFlags`) cause EPERM; the ACL's delete
    /// denials (see ``liftACL(at:)``) cause EACCES. Both are lifted for the
    /// rename (``liftLock(at:)``, then ``liftACL(at:)``) and put back on the
    /// published entry, ACL first. Shared by the copy engine and the directory
    /// synchronizer. Only for the app's own staged copies, never for an entry of
    /// the user.
    ///
    /// - Parameters:
    ///   - temp: The staged copy.
    ///   - parent: The folder to publish into (the folder of `temp`).
    ///   - name: The final name with its own bytes.
    ///   - rename: Performs the rename, never replacing an entry; the copy engine
    ///     passes its injectable renamer.
    /// - Returns: Whether the protection is back on the published entry; `true`
    ///   when the copy carried none.
    /// - Throws: The error of `rename` (``POSIXFileSystemError`` from the default
    ///   renamer); `temp` keeps its protection then.
    static func publishStaged(
        _ temp: URL, in parent: URL, as name: String,
        rename: (URL, URL, String, Bool) throws -> Void = {
            try POSIXFileSystem.rename($0, toParent: $1, name: $2, replacing: $3)
        }
    ) throws -> Bool {
        let lockedFlags = liftLock(at: temp)
        // After the lock: a locked entry's ACL cannot change.
        let acl = liftACL(at: temp)
        do {
            try rename(temp, parent, name, false)
        } catch {
            if let acl { setACL(acl, at: temp) }
            if let lockedFlags { setFlags(lockedFlags, at: temp) }
            throw error
        }
        let published = parent.appendingPathComponent(name)
        // The ACL before the lock, which would refuse it.
        let aclRestored = acl.map { setACL($0, at: published) } ?? true
        let lockRestored = lockedFlags.map { setFlags($0, at: published) } ?? true
        return aclRestored && lockRestored
    }

    /// Reads stored link bytes without following the link or normalizing its target.
    static func linkTargetBytes(at link: URL) throws -> Data {
        try link.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            // Match readlink's char * directly. It returns a byte count without a trailing NUL.
            return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX) + 1) { buffer in
                guard let output = buffer.baseAddress else { throw POSIXError(.ENOMEM) }
                let count = readlink(path, output, buffer.count)
                guard count >= 0 else {
                    let code = errno
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                guard count < buffer.count else { throw POSIXError(.ENAMETOOLONG) }
                return Data(bytes: output, count: count)
            }
        }
    }

    private static func error(_ code: Int32, _ message: String) -> Error {
        POSIXFileSystemError(code: code, message: message)
    }

    /// The reason for `code` in the user's language — for the errno values a
    /// file manager meets; anything else gets the system's English text.
    static func reason(for code: Int32) -> String {
        switch code {
        case EEXIST: return String(localized: "an item with that name already exists")
        case ENOTEMPTY: return String(localized: "the destination folder is not empty")
        case ENOENT: return String(localized: "the item no longer exists")
        case EACCES, EPERM: return String(localized: "no permission")
        case EROFS: return String(localized: "the volume is read-only")
        case ENOSPC: return String(localized: "the volume is full")
        case ENAMETOOLONG: return String(localized: "the name is too long")
        case EXDEV: return String(localized: "the destination is on another volume")
        default: return String(cString: strerror(code))
        }
    }
}

/// The stored names of one folder.
///
/// `names` maps a name in either Unicode form to the stored form. `twins` holds
/// the names that the folder stores in two forms at once: a volume that tells
/// "ä" (U+00E4) from "a" + U+0308 (NFS from a Linux server) can hold both.
/// `names` finds only one of the two, so an operation would give both entries
/// the same destination name. APFS, HFS+ and exFAT never hold such twins.
struct StoredNameListing {
    let names: [String: String]
    let twins: Set<String>

    /// Groups names as read from a folder (`readdir`).
    init(storedNames: [String]) {
        var names: [String: String] = [:]
        var twins: Set<String> = []
        for name in storedNames {
            if let other = names[name], !other.unicodeScalars.elementsEqual(name.unicodeScalars) {
                twins.insert(name)
            }
            names[name] = name
        }
        self.names = names
        self.twins = twins
    }
}

/// Stored names, read once per folder for the lifetime of an operation.
///
/// A batch of N items in a folder of N entries would otherwise read the
/// folder N times. Entries created during the operation are not in the
/// cache; a miss returns the URL's own component.
final class StoredNameCache {
    private var folders: [URL: StoredNameListing] = [:]
    private let listing: (URL) -> StoredNameListing

    /// - Parameter listing: Reads a folder's stored names; tests inject a listing.
    init(listing: @escaping (URL) -> StoredNameListing = POSIXFileSystem.storedNameListing) {
        self.listing = listing
    }

    private func names(in parent: URL) -> StoredNameListing {
        if let cached = folders[parent] { return cached }
        let read = listing(parent)
        folders[parent] = read
        return read
    }

    /// See ``POSIXFileSystem/storedName(of:)``.
    func storedName(of url: URL) -> String {
        names(in: url.deletingLastPathComponent()).names[url.lastPathComponent] ?? url.lastPathComponent
    }

    /// Whether the folder of `url` stores the entry's name in two Unicode forms (``StoredNameListing``).
    func hasUnicodeTwin(_ url: URL) -> Bool {
        names(in: url.deletingLastPathComponent()).twins.contains(url.lastPathComponent)
    }

    /// The stored name of the existing entry that `url` opens, also when only
    /// the case differs: on a case-insensitive volume "Foo.txt" opens "foo.txt".
    ///
    /// Exact match first; otherwise the single entry of the folder whose name
    /// matches ignoring case, with its own bytes. Used where an existing entry
    /// is set aside, so a rollback or the Trash entry keeps its real name.
    ///
    /// - Parameter url: The path of an existing entry.
    /// - Returns: The stored name, or the URL's own component on a miss or an
    ///   ambiguous match.
    func storedNameIgnoringCase(of url: URL) -> String {
        let stored = names(in: url.deletingLastPathComponent()).names
        let name = url.lastPathComponent
        if let exact = stored[name] { return exact }
        let matches = stored.values.filter { $0.compare(name, options: .caseInsensitive) == .orderedSame }
        return matches.count == 1 ? matches[0] : name
    }
}

/// A refused create or rename: `message` names the entry, `reason` the
/// errno in the user's language (``POSIXFileSystem/reason(for:)``).
struct POSIXFileSystemError: LocalizedError {
    let code: Int32
    let message: String

    var reason: String { POSIXFileSystem.reason(for: code) }
    var errorDescription: String? { "\(message): \(reason)" }
}
