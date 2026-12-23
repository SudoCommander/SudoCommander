import Foundation

/// F4 edits the regular file whose bytes were read. Ordinary uploads still
/// replace the selected directory entry, even when that entry is a link.
struct RemoteEditorBinding: Equatable, Sendable {
    enum EntryKind: String, Sendable { case file, link }

    /// Same GNU/BSD stat fields as the file transaction. Reading a file must not invalidate it (no atime).
    struct Stamp: Equatable, Sendable {
        let raw: String
        let size: Int64

        init?(_ raw: String) {
            let fields = raw.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 8, fields.prefix(6).allSatisfy({ UInt64($0) != nil }),
                  let size = Int64(fields[5]), size >= 0,
                  fields.suffix(2).allSatisfy({ field in
                      !field.isEmpty && field.utf8.allSatisfy { (48...57).contains($0) || $0 == 46 || $0 == 45 }
                          && Double(field)?.isFinite == true
                  }) else { return nil }
            self.raw = raw
            self.size = size
        }

        /// Rename can change ctime. Compare the device, inode and all the other fields of the stage.
        var publishedIdentity: Substring { raw[..<(raw.lastIndex(of: ":") ?? raw.endIndex)] }
    }

    let selectedURL: URL
    let kind: EntryKind
    let path: String
    let entry: Stamp
    let target: Stamp

    struct Invalidated: LocalizedError {
        var errorDescription: String? {
            String(localized: "The remote file or link changed. Nothing was saved. Reopen it before editing.")
        }
    }

    static var changed: Invalidated { Invalidated() }

    /// Retry a transport failure only with the original preconditions; never retry an invalid or uncertain write.
    func retained(after error: Error) -> Self? {
        error is Invalidated || error is RemoteUploadRecoveryError ? nil : self
    }

    static var readOnlyNote: String {
        String(localized: "Opened read-only: the remote file or link target could not be verified.")
    }

    /// NUL framing preserves legitimate spaces and newlines in a filename.
    static func decode(_ data: Data, selectedURL: URL) throws -> Self {
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == 5, fields[4].isEmpty, RemoteLocation.endpoint(for: selectedURL) != nil,
              let kind = String(bytes: fields[0], encoding: .utf8).flatMap(EntryKind.init(rawValue:)),
              let path = String(bytes: fields[1], encoding: .utf8), RemoteFileService.isSafeMutationPath(path),
              let entry = String(bytes: fields[2], encoding: .utf8).flatMap(Stamp.init),
              let target = String(bytes: fields[3], encoding: .utf8).flatMap(Stamp.init),
              kind == .link || entry == target else { throw Self.changed }
        return Self(selectedURL: selectedURL, kind: kind, path: path, entry: entry, target: target)
    }

    /// The path and type scp must read, independent of the possibly stale panel listing.
    func downloadItem() throws -> FileItem {
        guard let host = RemoteLocation.endpoint(for: selectedURL), let url = RemoteLocation.url(host: host, path: path) else {
            throw Self.changed
        }
        return FileItem(id: url.absoluteString, url: url, name: url.lastPathComponent, displayName: selectedURL.lastPathComponent,
                        kind: .regularFile, size: target.size, modificationDate: nil, typeDescription: "",
                        isHidden: false, isDirectoryLike: false)
    }

    func sameSelection(as other: Self) -> Bool {
        selectedURL == other.selectedURL && kind == other.kind && path.utf8.elementsEqual(other.path.utf8)
            && (kind == .file || entry == other.entry)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sameSelection(as: rhs) && lhs.entry == rhs.entry && lhs.target == rhs.target
    }

    /// A suffix sentinel keeps shell command substitution from dropping trailing newlines in the name.
    private static func inspect(path: String) -> String {
        """
        ed_original=\(RemoteLocation.shellQuote(path))
        ed_stat() {
          if stat -c '%d' -- "$1" >/dev/null 2>&1; then stat -c '%d:%i:%u:%g:%a:%s:%.9Y:%.9Z' -- "$1"
          else stat -f '%d:%i:%u:%g:%Lp:%z:%.9Fm:%.9Fc' "$1"; fi
        }
        ed_inspect() {
          [ -f "$ed_original" ] || return 1
          if [ -L "$ed_original" ]; then ed_kind=link; else ed_kind=file; fi
          ed_raw=$(realpath "$ed_original" && printf .) || return 1
          ed_suffix=$(printf '\\n.')
          case "$ed_raw" in *"$ed_suffix") ed_path=${ed_raw%"$ed_suffix"};; *) return 1;; esac
          [ -f "$ed_path" ] && [ ! -L "$ed_path" ] || return 1
          ed_entry=$(ed_stat "$ed_original") || return 1
          ed_target=$(ed_stat "$ed_path") || return 1
        }
        """
    }

    /// A server lacking realpath or a supported stat cannot grant edit access.
    static func probeScript(path: String) -> String {
        "set -eu\nLC_ALL=C; export LC_ALL\n" + inspect(path: path) + "\n"
            + #"if ed_inspect; then printf '%s\0%s\0%s\0%s\0' "$ed_kind" "$ed_path" "$ed_entry" "$ed_target"; "#
            + "else printf editor-changed; fi"
    }

    /// A known mismatch is acknowledged before stage creation, and again before publication,
    /// so it can be distinguished from a lost reply.
    var guardScript: String {
        Self.inspect(path: RemoteLocation.remotePath(for: selectedURL)) + "\n" + """
        if ! ed_inspect || [ "$ed_kind" != \(RemoteLocation.shellQuote(kind.rawValue)) ] ||
           [ "$ed_path" != \(RemoteLocation.shellQuote(path)) ] || [ "$ed_entry" != \(RemoteLocation.shellQuote(entry.raw)) ] ||
           [ "$ed_target" != \(RemoteLocation.shellQuote(target.raw)) ]; then printf 'editor-changed'; exit 0; fi
        """
    }
}
