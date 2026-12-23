import Foundation

// MARK: - F3 viewer routing (own file for testability)
//
// Pure decision core of quickLook(): which viewer opens for the current
// selection. Two properties are load-bearing, and tests pin both:
//
// 1. Order: PDF is probed before the text heuristic, because a "%PDF" header
//    can look like text. Rich documents come before the generic Quick Look
//    fallback (see `RichDocView` for Quick Look's table problem).
// 2. Laziness: the classifiers are closures, invoked only until one matches.
//    `isTextLike` reads file content (~4 KB) on the main actor, so probing it
//    for a PDF would add pointless latency.
//
// AppViewModel only executes the returned route (sheets, status message,
// Quick Look panel).

/// The viewer that F3 opens for the current selection.
enum ViewerRoute: Equatable {
    /// Empty selection — do nothing.
    case nothing
    /// Remote file: download a temporary copy first, then view it.
    case remoteDownload
    /// Remote folder: viewing is not supported, do nothing.
    case skipRemoteDirectory
    /// Local PDF — built-in PDFKit viewer.
    case pdfViewer
    /// Local text-like file (source, config, HTML …) — built-in source viewer.
    case sourceViewer
    /// Local office document (docx/doc/odt) — built-in rich viewer.
    case richDocViewer
    /// Everything else (images, directories, …) — system Quick Look panel.
    case quickLookPanel
}

/// Decides which viewer F3 opens; pure and unit-tested.
enum FileViewerRouter {
    /// The production entry point. Remote items and folders never cause a local file probe.
    /// Local and downloaded files share one classification; at most one prefix is read.
    static func route(fileURL: URL?, isRemote: Bool = false, isDirectoryLike: Bool = false) throws -> ViewerRoute {
        let kind: TextFileClassifier.Kind
        if let fileURL, !isRemote, !isDirectoryLike {
            kind = try TextFileClassifier.kindForOpening(of: fileURL)
        } else {
            kind = .other
        }
        return route(hasSelection: fileURL != nil, isRemote: isRemote, isDirectoryLike: isDirectoryLike,
                     isPDF: { kind == .pdf }, isTextLike: { kind == .text }, isRichDocument: { kind == .richDocument })
    }

    /// Chooses the viewer by the first selected item.
    ///
    /// The three classifier closures are evaluated lazily, in the order PDF, text, rich document.
    /// They never run for remote items or folders.
    ///
    /// - Parameters:
    ///   - hasSelection: `false` means an empty selection.
    ///   - isRemote: Whether the item lives on a remote (SFTP) location.
    ///   - isDirectoryLike: Whether the item is a folder or folder-like entry.
    ///   - isPDF: Probe for a PDF file; checked first.
    ///   - isTextLike: Probe for a text-like file; may read file content.
    ///   - isRichDocument: Probe for an office document (docx/doc/odt).
    /// - Returns: The ``ViewerRoute`` to execute.
    static func route(hasSelection: Bool,
                      isRemote: Bool,
                      isDirectoryLike: Bool,
                      isPDF: () -> Bool,
                      isTextLike: () -> Bool,
                      isRichDocument: () -> Bool) -> ViewerRoute {
        guard hasSelection else { return .nothing }
        if isRemote {
            return isDirectoryLike ? .skipRemoteDirectory : .remoteDownload
        }
        if !isDirectoryLike {
            // Cascade order is semantic — see header comment.
            if isPDF() { return .pdfViewer }
            if isTextLike() { return .sourceViewer }
            if isRichDocument() { return .richDocViewer }
        }
        return .quickLookPanel
    }
}
