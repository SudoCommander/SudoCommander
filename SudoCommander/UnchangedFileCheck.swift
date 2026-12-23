import Foundation

/// Decides whether a destination file can be treated as an unchanged copy of the source.
///
/// The rule is rsync's default quick check: same size and same modification
/// date. SudoCommander's own copies keep the modification date (`copyfile`
/// with `COPYFILE_METADATA` in the copy engine, `FileManager.copyItem` in the
/// sync executor), so after a copy both sides match and a later run can skip
/// the file. The folder merge (F5 onto an existing folder) and the quick mode
/// of the directory sync share this one rule (ADR 0019).
///
/// Known limit: a content change that keeps both the size and the
/// modification date — e.g. by a tool that resets the date — is not detected,
/// as with rsync without `--checksum`. The sync's SHA-256 mode is the exact path.
enum UnchangedFileCheck {
    /// Tolerance for comparing modification dates: two seconds.
    ///
    /// FAT/exFAT store modification times in two-second steps. The tolerance is
    /// also the threshold of ``FileOperationService/isNewer(_:than:)``, so a date
    /// difference falls into exactly one of three ranges: within the tolerance
    /// a same-size file is unchanged; beyond it the destination or the source is
    /// the newer side.
    static let dateTolerance: TimeInterval = 2

    /// Whether two regular files with these sizes and dates count as unchanged.
    ///
    /// The caller makes sure both entries are regular files.
    ///
    /// - Parameters:
    ///   - sourceSize: Size of the source file in bytes.
    ///   - sourceDate: Modification date of the source file, if known.
    ///   - destinationSize: Size of the destination file in bytes.
    ///   - destinationDate: Modification date of the destination file, if known.
    /// - Returns: `true` only if the sizes are equal, both dates are known and
    ///   they lie at most ``dateTolerance`` apart. A missing date gives `false`:
    ///   copying is the safe direction.
    static func isUnchanged(sourceSize: Int64, sourceDate: Date?,
                            destinationSize: Int64, destinationDate: Date?) -> Bool {
        guard sourceSize == destinationSize, let sourceDate, let destinationDate else { return false }
        return abs(sourceDate.timeIntervalSince(destinationDate)) <= dateTolerance
    }

    /// The size of `source` if `destination` is an unchanged copy of it.
    ///
    /// Reads both entries without following a final symlink. Only two regular
    /// files can be unchanged: a symlink's size is the length of its target
    /// path and says nothing about content, so link pairs, folders and special
    /// files always give `nil`.
    ///
    /// - Parameters:
    ///   - source: The source entry.
    ///   - destination: The destination entry with the same name.
    ///   - fileManager: Reads the attributes.
    /// - Returns: The size in bytes when both are regular files that pass
    ///   ``isUnchanged(sourceSize:sourceDate:destinationSize:destinationDate:)``;
    ///   `nil` otherwise, also when an attribute cannot be read.
    static func unchangedFileSize(source: URL, destination: URL, fileManager: FileManager) -> Int64? {
        guard let sourceAttributes = try? fileManager.attributesOfItem(atPath: source.path),
              let destinationAttributes = try? fileManager.attributesOfItem(atPath: destination.path),
              sourceAttributes[.type] as? FileAttributeType == .typeRegular,
              destinationAttributes[.type] as? FileAttributeType == .typeRegular,
              let sourceSize = (sourceAttributes[.size] as? NSNumber)?.int64Value,
              let destinationSize = (destinationAttributes[.size] as? NSNumber)?.int64Value
        else { return nil }
        let unchanged = isUnchanged(
            sourceSize: sourceSize, sourceDate: sourceAttributes[.modificationDate] as? Date,
            destinationSize: destinationSize, destinationDate: destinationAttributes[.modificationDate] as? Date)
        return unchanged ? sourceSize : nil
    }
}
