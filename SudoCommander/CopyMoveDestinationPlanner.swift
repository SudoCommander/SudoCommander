import Foundation

// MARK: - Destination-path decision (extracted from AppViewModel)

/// Pure decision pipeline of the local copy/move destination dialog.
///
/// Steps: default directory, relative-path resolution, redirect into an
/// existing folder, name validation, self-nesting guard, create-or-fail probe.
/// File-system access is injected as a `probe` closure, so every branch is
/// testable without a UI. AppViewModel keeps only the prompt, the error
/// presentation and the actual mkdir.
enum CopyMoveDestinationPlanner {
    /// The single selected source (only set when exactly one item is copied or moved).
    struct SingleSource: Equatable {
        let name: String
        let isDirectory: Bool
    }

    /// A directory-like source item (for the self-nesting guard).
    struct FolderSource: Equatable {
        let name: String
        /// `url.standardizedFileURL.path` of the source folder.
        let standardizedPath: String
    }

    /// What exists at a given path.
    ///
    /// macOS packages (`.app`, `.xcodeproj`, `.rtfd`, …) are directories on disk
    /// but are presented like files: a single file must not silently redirect
    /// *inside* a package, while targeting a package explicitly as a folder
    /// remains allowed.
    enum Probe: Equatable { case missing, file, directory, package }

    /// Outcome of one dialog round.
    enum Decision: Equatable {
        /// Use `dirPath` (standardized); create it first when `createDirectory`.
        case proceed(dirPath: String, singleName: String?, createDirectory: Bool)
        /// The target name of a single item is invalid (contains "/", or is "." or "..").
        case invalidTargetName(String)
        /// Destination lies inside (or is) one of the source folders.
        case selfNesting(sourceName: String)
        /// The destination, or its nearest existing ancestor, is a file; `path` names that file.
        case destinationIsFile(path: String)
    }

    /// Decides whether the full input `dir/<name>` is the destination directory rather than the target path.
    ///
    /// If so, the source keeps its original name and lands inside it. Only
    /// for FILE sources whose full path happens to be an existing folder —
    /// so a file doesn't accidentally overwrite a folder of the same name.
    ///
    /// For FOLDER sources this MUST be false: `dir/<name>` is exactly the
    /// target to overwrite there; a reinterpretation would nest the source
    /// inside (`dir/Test/Test`) instead of merging it.
    static func redirectSingleIntoExistingDir(sourceIsDirectory: Bool,
                                              fullIsExistingDirectory: Bool) -> Bool {
        !sourceIsDirectory && fullIsExistingDirectory
    }

    /// Decides the destination for one dialog round.
    ///
    /// The order is semantic: default dir and relative-path resolution before
    /// the redirect, name validation before standardization, nesting guard
    /// before the existence probe.
    ///
    /// - Parameters:
    ///   - rawDirPath: The directory entered in the dialog; empty means `defaultDirPath`.
    ///   - rawSingleName: The target name entered for a single item, if any.
    ///   - defaultDirPath: Fallback directory for an empty input.
    ///   - singleSource: The source when exactly one item is copied/moved.
    ///   - folderSources: All directory-on-disk sources (folders and packages), for the self-nesting guard.
    ///   - probe: Reports what exists at a path (injected filesystem access).
    ///   - canonicalize: Canonicalizes a path (resolving symlinks and on-disk case) for the
    ///     self-nesting check; defaults to identity for pure tests.
    static func decide(
        dirPath rawDirPath: String,
        singleName rawSingleName: String?,
        defaultDirPath: String,
        singleSource: SingleSource?,
        folderSources: [FolderSource],
        probe: (String) -> Probe,
        canonicalize: (String) -> String = { $0 }
    ) -> Decision {
        // Only a name without a folder typed → default destination folder.
        var dirPath = rawDirPath.isEmpty ? defaultDirPath : rawDirPath
        var singleName = rawSingleName
        // A relative folder ("sub/x", "../other") counts from the destination
        // folder the dialog offered. `URL(fileURLWithPath:)` alone would resolve
        // it against the working directory, which is "/" for an app launched
        // from the Finder.
        if !dirPath.hasPrefix("/") {
            dirPath = (defaultDirPath as NSString).appendingPathComponent(dirPath)
        }

        // Full input already an existing folder (single FILE source)?
        // Then it is the target directory and the file keeps its name.
        // Packages return `.package`, so a file never redirects inside a bundle.
        if let source = singleSource, let name = singleName {
            let full = (dirPath as NSString).appendingPathComponent(name)
            if redirectSingleIntoExistingDir(sourceIsDirectory: source.isDirectory,
                                             fullIsExistingDirectory: probe(full) == .directory) {
                dirPath = full
                singleName = source.name
            }
        }

        if let n = singleName, n.contains("/") || n == "." || n == ".." {
            return .invalidTargetName(n)
        }

        let dirStd = URL(fileURLWithPath: dirPath).standardizedFileURL.path
        let canonicalDir = canonicalize(dirStd)

        // No copying/moving a folder into itself or one of its subfolders —
        // the "+ /" suffix keeps siblings with a common prefix ("/a/bc" vs.
        // "/a/b") out of the trap. Canonicalization catches parent symlinks
        // and case differences on case-insensitive volumes before mkdir runs.
        for src in folderSources {
            let canonicalSrc = canonicalize(src.standardizedPath)
            let prefix = canonicalSrc == "/" ? "/" : canonicalSrc + "/"
            if canonicalDir == canonicalSrc || canonicalDir.hasPrefix(prefix) {
                return .selfNesting(sourceName: src.name)
            }
        }

        switch probe(dirStd) {
        case .file:
            return .destinationIsFile(path: dirStd)
        case .directory, .package:
            return .proceed(dirPath: dirStd, singleName: singleName, createDirectory: false)
        case .missing:
            // "…/alpha.txt/sub" must not be offered for creation: the mkdir
            // would fail with a Cocoa text about "alpha.txt".
            let ancestor = nearestExistingAncestor(of: dirStd, probe: probe)
            if probe(ancestor) == .file { return .destinationIsFile(path: ancestor) }
            return .proceed(dirPath: dirStd, singleName: singleName, createDirectory: true)
        }
    }

    /// The closest existing ancestor of a missing `path` ("/" at the latest).
    static func nearestExistingAncestor(of path: String, probe: (String) -> Probe) -> String {
        var current = path
        while current != "/" {
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current, !parent.isEmpty else { return "/" }
            current = parent
            if probe(current) != .missing { return current }
        }
        return "/"
    }

    /// The folders that creating the missing `path` adds below its nearest existing ancestor, e.g. "p/q/r".
    ///
    /// The confirm dialog names all of them.
    static func missingSubpath(of path: String, probe: (String) -> Probe) -> String {
        let ancestor = nearestExistingAncestor(of: path, probe: probe)
        let prefix = ancestor.hasSuffix("/") ? ancestor : ancestor + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return (path as NSString).lastPathComponent }
        return String(path.dropFirst(prefix.count))
    }

    /// Probe over the local file system.
    static func fileSystemProbe(_ path: String) -> Probe {
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
            // A dangling link occupies its name. Never offer to create a directory through it.
            return (try? fm.destinationOfSymbolicLink(atPath: path)) != nil ? .file : .missing
        }
        guard isDirectory.boolValue else { return .file }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
            return .package
        }
        return .directory
    }
}
