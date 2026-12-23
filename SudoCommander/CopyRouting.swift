import Foundation

// MARK: - F5/F6 routing + remote upload destination (extracted)
//
// The pure routing cores of copy (F5) and move (F6): which flow handles the
// current combination of panels (local or remote), and how a remote upload
// destination is validated. AppViewModel keeps the flows themselves (dialogs,
// tasks, reloads); tests pin the decisions here.

/// Where a copy (F5) goes for a given combination of panels.
enum CopyRoute: Equatable {
    /// Local → local (incl. SMB/volumes): editable destination dialog.
    case localToLocal
    /// Server → server: not supported yet (status message).
    case serverToServerUnsupported
    /// Local → server: upload with remote destination dialog.
    case upload
    /// Server → local: download with local destination dialog.
    case download
}

/// What a move (F6) does for a given combination of panels.
///
/// The order is semantic: the same-folder check comes first (F6 in the same
/// folder means rename), then the remote routing.
enum MoveRoute: Equatable {
    /// Same folder, exactly one item → inline rename.
    case renameSingle
    /// Same folder, several items → abort with a status message.
    case abortSameDirectory
    /// Both panels remote → same-server SFTP rename.
    case remoteToRemote
    /// One side remote, one local → unsupported (use F5 + delete).
    case mixedUnsupported
    /// Local → local: destination dialog like copy.
    case localToLocal
}

/// Pure routing decisions for copy (F5) and move (F6).
enum CopyRoutePlanner {
    /// Chooses the copy flow for the given source and destination panels.
    ///
    /// - Parameters:
    ///   - srcIsRemote: Whether the source panel shows a remote server.
    ///   - dstIsRemote: Whether the destination panel shows a remote server.
    static func copyRoute(srcIsRemote: Bool, dstIsRemote: Bool) -> CopyRoute {
        switch (srcIsRemote, dstIsRemote) {
        case (false, false): return .localToLocal
        case (true, true): return .serverToServerUnsupported
        case (false, true): return .upload
        case (true, false): return .download
        }
    }

    /// Chooses the move flow; the same-directory check takes precedence over remote routing.
    ///
    /// - Parameters:
    ///   - sameDirectory: Whether both panels show the same folder.
    ///   - itemCount: Number of selected items.
    ///   - srcIsRemote: Whether the source panel shows a remote server.
    ///   - dstIsRemote: Whether the destination panel shows a remote server.
    static func moveRoute(sameDirectory: Bool, itemCount: Int,
                          srcIsRemote: Bool, dstIsRemote: Bool) -> MoveRoute {
        if sameDirectory {
            return itemCount == 1 ? .renameSingle : .abortSameDirectory
        }
        if srcIsRemote || dstIsRemote {
            return srcIsRemote && dstIsRemote ? .remoteToRemote : .mixedUnsupported
        }
        return .localToLocal
    }
}

/// Pure validation pipeline of the remote upload destination dialog.
///
/// `askRemoteUploadDestination` runs it. The order of the checks is semantic:
/// default dir, absolute-path check, name check, then the `mkdir -p` decision.
enum RemoteUploadDestinationPlanner {
    /// Outcome of one validation round of the dialog.
    enum Decision: Equatable {
        /// Upload into `dir`; run `mkdir -p` first when `needsEnsureDirectory`
        /// (server root "/" always exists and would trip the safety guard).
        case proceed(dir: String, singleName: String?, needsEnsureDirectory: Bool)
        /// Remote paths must be absolute (no local tilde expansion either).
        case notAbsolute
        /// The target name of a single item is invalid (contains "/", or is "." or "..").
        case invalidTargetName(String)
    }

    /// Base directory shown in the dialog: server root when the panel has
    /// no remote path yet.
    static func baseDir(remoteDir: String) -> String {
        remoteDir.isEmpty ? "/" : remoteDir
    }

    /// Validates the dialog input and decides where the upload goes.
    ///
    /// An empty directory falls back to `baseDir`; the directory must be absolute;
    /// a single target name must not contain "/" or be "." / "..".
    ///
    /// - Parameters:
    ///   - rawDirPath: The directory entered in the dialog.
    ///   - rawSingleName: The target file name entered for a single item, if any.
    ///   - baseDir: Fallback directory for an empty input.
    ///   - isSingle: Whether exactly one item is uploaded; otherwise the name is dropped.
    static func decide(dirPath rawDirPath: String, singleName rawSingleName: String?,
                       baseDir: String, isSingle: Bool) -> Decision {
        let dir = rawDirPath.isEmpty ? baseDir : rawDirPath
        guard dir.hasPrefix("/") else { return .notAbsolute }
        if let n = rawSingleName, n.contains("/") || n == "." || n == ".." {
            return .invalidTargetName(n)
        }
        return .proceed(dir: dir,
                        singleName: isSingle ? rawSingleName : nil,
                        needsEnsureDirectory: dir != "/")
    }
}
