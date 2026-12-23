import SwiftUI
import AppKit
import PDFKit

/// The request and the displayed sheet both own the downloaded copy. Removing the last
/// owner after dismissal (or a never-presented request) releases this one temporary directory.
final class RemoteDocumentPreview {
    let directory: URL
    let displayName: String

    init(directory: URL, displayName: String) {
        self.directory = directory
        self.displayName = displayName
    }

    deinit {
        POSIXFileSystem.makeRemovable(directory)
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Rich document viewer (docx/doc/odt)

/// Request for the rich document viewer (docx/doc/odt).
struct RichDocViewerRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// Opened from a content search: the text to find (see `ViewerFind`).
    var findText: String?
    var remoteCopy: RemoteDocumentPreview?
}

/// Read-only viewer for Office documents (docx/doc/odt).
///
/// It renders with `NSAttributedString(url:)`, the Cocoa text engine TextEdit uses.
/// Quick Look's Office generator is avoided: a full-width table with a tiny column width (`gridCol`)
/// comes out as garbled vertical text. The Cocoa text engine ignores such widths and lets the text flow.
/// The AppKit importers are main-thread-only, so a large document blocks the UI while it loads.
struct RichDocView: View {
    let request: RichDocViewerRequest
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppViewModel
    @State private var attributed: NSAttributedString?
    @State private var loadError: String?
    @State private var zoom: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(request.remoteCopy?.displayName ?? request.url.lastPathComponent)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if attributed != nil { ZoomControls(zoom: $zoom, resetToken: appModel.viewerZoomResetToken) }
                if request.remoteCopy == nil {
                    Button("Open in Default Application") { NSWorkspace.shared.open(request.url) }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let loadError {
                VStack { Spacer(); Text(loadError).foregroundStyle(.red); Spacer() }
                    .frame(maxWidth: .infinity)
            } else if let attributed {
                RichTextView(attributed: attributed, zoom: $zoom,
                             findTrigger: appModel.sourceViewerFindToken, initialFind: request.findText)
            } else {
                VStack { Spacer(); ProgressView("Loading document …"); Spacer() }
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(width: 820, height: 620)
        // Runs on the main actor. `.task(id:)` is cancelled when the sheet
        // closes or the document changes. The parse itself cannot be
        // interrupted, but its result is then not written into a discarded view.
        .task(id: request.id) { await loadDocument() }
    }

    @MainActor
    private func loadDocument() async {
        let url = request.url
        // The AppKit office importers (docx/doc/odt; partly WebKit/RTFD inside)
        // are main-thread-only. Do not parse on a background thread.
        // Load in the light (Aqua) appearance: dynamic default text colors then
        // resolve to black. In dark mode they would resolve to white, which is
        // invisible on the forced white page.
        var parsed: NSAttributedString?
        var parseError: Error?
        let work = {
            do {
                parsed = try NSAttributedString(url: url, options: [:], documentAttributes: nil)
            } catch { parseError = error }
        }
        if let aqua = NSAppearance(named: .aqua) {
            aqua.performAsCurrentDrawingAppearance(work)
        } else {
            work()
        }
        if Task.isCancelled { return }
        if let parsed {
            attributed = parsed
        } else {
            loadError = String(localized: "Could not display document:\n\(parseError?.localizedDescription ?? String(localized: "Unknown error"))")
        }
    }
}

/// Read-only rich-text NSTextView (tables/formatting) for the rich viewer.
private struct RichTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    @Binding var zoom: CGFloat
    /// Incremented by ⌘F in the app → opens the find bar.
    var findTrigger: Int = 0
    /// Content-search term to reveal once (see `ViewerFind`).
    var initialFind: String?

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        ViewerZoom.configure(scrollView, initial: zoom, coordinator: context.coordinator)
        // Render the document on a white page, as Word and TextEdit do.
        // Otherwise black or colored text would sit on a dark background in
        // dark mode and be unreadable. The forced light appearance also makes
        // dynamic system colors (e.g. the default text color) resolve for light mode.
        scrollView.appearance = NSAppearance(named: .aqua)
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .white
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = true
            textView.usesFindBar = true
            textView.isIncrementalSearchingEnabled = true
            textView.appearance = NSAppearance(named: .aqua)
            textView.drawsBackground = true
            textView.backgroundColor = .white
            textView.textContainerInset = NSSize(width: 16, height: 18)
            textView.textStorage?.setAttributedString(attributed)
            context.coordinator.lastSet = attributed
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.zoom = $zoom   // Keep binding fresh (navigation)
        // Reset only when the document actually changes. Otherwise every
        // SwiftUI re-render would reset the scroll position and the selection.
        if context.coordinator.lastSet !== attributed {
            textView.textStorage?.setAttributedString(attributed)
            context.coordinator.lastSet = attributed
        }
        ViewerZoom.apply(zoom, to: scrollView, coordinator: context.coordinator)
        if context.coordinator.lastFindToken != findTrigger {
            context.coordinator.lastFindToken = findTrigger
            ViewerFind.showFindBar(in: textView)
        }
        if let term = initialFind, !context.coordinator.didRevealInitialFind {
            context.coordinator.didRevealInitialFind = true
            DispatchQueue.main.async { ViewerFind.reveal(term, in: textView) }
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(zoom: $zoom)
        coordinator.lastFindToken = findTrigger   // no find bar on the first render
        return coordinator
    }

    final class Coordinator: ViewerZoomSyncing {
        /// The attributed string last set on the text view; compared by identity to skip redundant resets.
        var lastSet: NSAttributedString?
        var didRevealInitialFind = false
        var lastFindToken = 0
        var zoom: Binding<CGFloat>
        weak var zoomScrollView: NSScrollView?
        var zoomObservers: [NSObjectProtocol] = []
        var isLiveMagnifying = false

        init(zoom: Binding<CGFloat>) { self.zoom = zoom }

        deinit { ViewerZoom.removeObservers(from: self) }
    }
}

// MARK: - PDF viewer (with zoom like the text viewer)

/// Request for the PDF viewer.
struct PDFViewerRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// Opened from a content search: the text to highlight (see `ViewerFind`).
    var findText: String?
    var remoteCopy: RemoteDocumentPreview?
}

/// Read-only PDF viewer based on PDFKit.
///
/// Like the text and rich-document viewers, it offers `ZoomControls` (⌘+/⌘−/⌘0) and trackpad pinch zoom.
/// 100 % is the original size (PDFView `scaleFactor` 1.0).
/// ⌘F opens the viewer's own find bar (see `PDFFindModel`).
struct PDFViewerView: View {
    let request: PDFViewerRequest
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppViewModel
    @State private var document: PDFDocument?
    @State private var loadError: String?
    @State private var zoom: CGFloat = 1.0
    @StateObject private var find = PDFFindModel()
    @FocusState private var findFieldFocused: Bool

    #if DEBUG
    /// Host the open search bar without reading the user's find pasteboard.
    static func testingWithFindBar(request: PDFViewerRequest) -> Self {
        var viewer = Self(request: request)
        let model = PDFFindModel()
        model.open(prefill: nil)
        viewer._find = StateObject(wrappedValue: model)
        return viewer
    }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(request.remoteCopy?.displayName ?? request.url.lastPathComponent)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if document != nil {
                    Button { showFindBar() } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Find (⌘F)")
                        .help("Find (⌘F)")
                    ZoomControls(zoom: $zoom, resetToken: appModel.viewerZoomResetToken)
                }
                if request.remoteCopy == nil {
                    Button("Open in Default Application") { NSWorkspace.shared.open(request.url) }
                }
                Button("Done") { dismiss() }
                    // While the find bar is open, Escape closes the bar first.
                    .keyboardShortcut(find.isVisible ? nil : .cancelAction)
            }
            .padding(12)
            if find.isVisible { findBar }
            Divider()
            if let loadError {
                VStack { Spacer(); Text(loadError).foregroundStyle(.red); Spacer() }
                    .frame(maxWidth: .infinity)
            } else if let document {
                PDFKitView(document: document, zoom: $zoom, initialFind: request.findText, find: find)
            } else {
                VStack { Spacer(); ProgressView("Loading PDF …"); Spacer() }
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(width: 860, height: 680)
        .task(id: request.id) { await loadDocument() }
        .onChange(of: appModel.sourceViewerFindToken) { _, _ in showFindBar() }
    }

    private var findBar: some View {
        HStack(spacing: 4) {
            TextField("Find", text: $find.text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .focused($findFieldFocused)
                .onSubmit { find.submit() }
                // Escape in the field closes the bar, not the viewer. The sheet
                // receives Escape before any button shortcut does.
                .onExitCommand { find.close() }
            Button { find.step(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(find.matches.isEmpty)
                .accessibilityLabel("Previous match")
                .help("Previous match")
            Button { find.step(1) } label: { Image(systemName: "chevron.right") }
                .disabled(find.matches.isEmpty)
                .accessibilityLabel("Next match")
                .help("Next match")
            Text(find.statusText)
                .font(.caption)
                .foregroundStyle(Color.themeInfoText)
                .frame(minWidth: 70, alignment: .leading)
            Spacer()
            Button("Done") { find.close() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func showFindBar() {
        guard document != nil else { return }
        find.open(prefill: NSPasteboard(name: .find).string(forType: .string))
        findFieldFocused = true
    }

    @MainActor
    private func loadDocument() async {
        // PDFDocument(url:) reads only the header and the cross-reference
        // table; pages load lazily. It is fast even for large PDFs, so it
        // runs on the main actor.
        if let doc = PDFDocument(url: request.url) {
            document = doc
        } else {
            loadError = String(localized: "Could not display PDF.")
        }
    }
}

/// Wraps `PDFView` and binds the zoom level to its `scaleFactor`.
///
/// 1.0 is 100 %, the original size. Pinch zoom stays in sync with the `ZoomControls`,
/// within the same bounds as the text viewer (`ViewerZoom`).
private struct PDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var zoom: CGFloat
    /// Content-search term to highlight once (see `ViewerFind`).
    var initialFind: String?
    /// The viewer's find bar; receives the view to search in.
    var find: PDFFindModel?

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.autoScales = false
        view.minScaleFactor = ViewerZoom.minZoom
        view.maxScaleFactor = ViewerZoom.maxZoom
        view.scaleFactor = ViewerZoom.clamp(zoom)
        view.backgroundColor = .underPageBackgroundColor
        context.coordinator.pdfView = view
        context.coordinator.observe()
        find?.pdfView = view
        if let term = initialFind {
            DispatchQueue.main.async {
                ViewerFind.reveal(term, in: view)
                find?.adopt(term: term)
            }
        }
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        context.coordinator.zoom = $zoom
        let target = ViewerZoom.clamp(zoom)
        // Set only on a real change; otherwise re-render and notification would loop.
        if abs(view.scaleFactor - target) > 0.001 {
            view.scaleFactor = target
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(zoom: $zoom) }

    final class Coordinator: NSObject {
        var zoom: Binding<CGFloat>
        weak var pdfView: PDFView?
        private var observer: NSObjectProtocol?

        init(zoom: Binding<CGFloat>) { self.zoom = zoom }

        /// Mirrors pinch zoom and other `scaleFactor` changes into the binding.
        ///
        /// The percentage shown by `ZoomControls` stays in sync.
        func observe() {
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged, object: pdfView, queue: .main
            ) { [weak self] _ in
                guard let self, let view = self.pdfView else { return }
                let level = ViewerZoom.clamp(view.scaleFactor)
                if abs(self.zoom.wrappedValue - level) > 0.001 {
                    self.zoom.wrappedValue = level
                }
            }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

/// Find state of the PDF viewer's own find bar.
///
/// `NSTextView` brings the system find bar; `PDFView` does not, so the PDF viewer brings this one for ⌘F.
/// Matches are found case-insensitively and all highlighted; Return and the arrow buttons step through them.
@MainActor
final class PDFFindModel: ObservableObject {
    /// The view searched in; set by the PDF view when it is created.
    weak var pdfView: PDFView?
    @Published private(set) var isVisible = false
    @Published var text = ""
    @Published private(set) var matches: [PDFSelection] = []
    @Published private(set) var currentIndex = 0
    /// The text the current `matches` belong to; "" before the first search.
    @Published private(set) var searchedText = ""

    /// "2 of 5", "Not found", or nothing before the first search.
    var statusText: String {
        guard !searchedText.isEmpty else { return "" }
        guard !matches.isEmpty else { return String(localized: "Not found") }
        return String(localized: "\(currentIndex + 1) of \(matches.count)")
    }

    /// Shows the bar; an empty field takes the system find text, as the text viewers do.
    func open(prefill: String?) {
        isVisible = true
        if text.isEmpty, let prefill { text = prefill }
    }

    /// Handles Return: a changed text starts a new search, the same text moves to the next match.
    func submit() {
        if text == searchedText, !matches.isEmpty {
            step(1)
        } else {
            search()
        }
    }

    /// Finds `text` in the whole document and shows the first match.
    ///
    /// The text also goes to the system find pasteboard.
    func search() {
        searchedText = text
        guard let pdfView else { return }
        ViewerFind.setFindPasteboard(text)
        matches = ViewerFind.highlightMatches(of: text, in: pdfView)
        currentIndex = 0
        showCurrent()
    }

    /// Adopts the term the viewer was opened with (content search).
    ///
    /// The bar stays hidden, but Return after ⌘F continues from the first match.
    func adopt(term: String) {
        text = term
        searchedText = term
        matches = pdfView?.highlightedSelections ?? []
        currentIndex = 0
    }

    /// Moves to the next (`1`) or previous (`-1`) match, wrapping around.
    func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        currentIndex = (currentIndex + delta % matches.count + matches.count) % matches.count
        showCurrent()
    }

    /// Hides the bar and removes the highlights.
    func close() {
        isVisible = false
        matches = []
        searchedText = ""
        pdfView?.clearSelection()
        pdfView?.highlightedSelections = nil
        pdfView?.documentView?.needsDisplay = true
        pdfView?.window?.makeFirstResponder(pdfView)
    }

    private func showCurrent() {
        guard let pdfView, matches.indices.contains(currentIndex) else { return }
        let match = matches[currentIndex]
        pdfView.setCurrentSelection(match, animate: false)
        pdfView.go(to: match)
    }
}
