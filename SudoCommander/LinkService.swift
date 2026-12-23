import Foundation

/// Creates a symbolic link or a Finder alias to a file or folder.
///
/// The new entry gets the source's name; a taken name gets " 2", " 3" … before
/// its extension.
enum LinkService {
    /// The kind of link to create.
    enum Kind: Equatable { case symbolicLink, alias }

    /// Creates a link to `source` in `directory`.
    ///
    /// A symbolic link stores the absolute path; an alias stores a Finder
    /// bookmark, which keeps working when the original is moved on the same volume.
    ///
    /// - Parameters:
    ///   - kind: Symbolic link or Finder alias.
    ///   - source: The file or folder the link points to.
    ///   - directory: The folder in which the link is created.
    /// - Returns: The URL of the created link.
    /// - Throws: ``POSIXFileSystemError`` if the symbolic link cannot be created;
    ///   errors from creating the bookmark data (e.g. `source` does not exist) or
    ///   from writing the alias file are rethrown.
    @discardableResult
    static func create(_ kind: Kind, to source: URL, in directory: URL) throws -> URL {
        let destination = try AppViewModel.freeLocalURL(dir: directory, name: source.lastPathComponent)
        switch kind {
        case .symbolicLink:
            try POSIXFileSystem.createSymbolicLink(
                in: directory,
                name: POSIXFileSystem.name(destination.lastPathComponent, like: POSIXFileSystem.storedName(of: source)),
                destination: source.path)
        case .alias:
            let data = try source.bookmarkData(
                options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(data, to: destination)
        }
        return destination
    }
}
