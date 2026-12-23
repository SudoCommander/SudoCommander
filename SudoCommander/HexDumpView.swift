import SwiftUI
import AppKit

/// Hex dump of a ``HexEditBuffer``: per line the offset (at least 8 hex digits), 16 bytes (grouped 8+8) and ASCII.
///
/// Non-printable bytes show as "." in the ASCII column. Only the viewport and a small margin are rendered.
/// The bytes of `highlight` (a search match) are marked in both columns and scrolled into view.
/// In edit mode a click sets the cursor, and keys overwrite bytes; changed bytes are shown in red.
struct HexDumpView: View {
    @ObservedObject var buffer: HexEditBuffer
    var highlight: HexSearch.Match?
    var editing = false
    @FocusState private var focused: Bool
#if DEBUG
    /// Counts formatted rows in the hosting-view regression for distant jumps.
    var didFormatRow: ((Int) -> Void)?
#endif

    private static let fontSize: CGFloat = 13
    /// Width of one character of the monospaced font, for mapping clicks to bytes.
    private static let characterWidth: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        return ("0" as NSString).size(withAttributes: [.font: font]).width
    }()
    private let bytesPerRow = HexLayout.bytesPerRow
    private var rowCount: Int { buffer.count / bytesPerRow + (buffer.count % bytesPerRow == 0 ? 0 : 1) }

    var body: some View {
        HexViewport(rowCount: rowCount, cursor: editing ? buffer.cursor : nil,
                    cursorRevision: buffer.cursorRevision, match: highlight, characterWidth: Self.characterWidth) { row in
            HexRow(line: line(for: row), editing: editing, fontSize: Self.fontSize) { xPosition in
                select(row: row, xPosition: xPosition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if buffer.count == 0 {
                Text("File is empty").foregroundStyle(.secondary)
            }
        }
        .focusable(editing)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
        .onChange(of: highlight) { _, match in
            if editing, let match { buffer.setCursor(match.offset) }
        }
        .onChange(of: editing, initial: true) { wasEditing, isEditing in
            focused = isEditing
            // Entering edit mode from a search edits that match. Returning
            // from text mode preserves the user's later cursor movement.
            if isEditing, !wasEditing, let highlight { buffer.setCursor(highlight.offset) }
        }
    }

    private func select(row: Int, xPosition: CGFloat) {
        guard let hit = HexLayout.hit(column: Int(xPosition / Self.characterWidth), rowOffset: row * bytesPerRow) else { return }
        let offset = row * bytesPerRow + hit.index
        guard offset < buffer.count else { return }
        buffer.setCursor(offset, column: hit.column)
        focused = true
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard editing, press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
        switch press.key {
        case .leftArrow, .delete: buffer.moveCursor(by: -1)
        case .rightArrow: buffer.moveCursor(by: 1)
        case .upArrow: buffer.moveCursor(by: -bytesPerRow)
        case .downArrow: buffer.moveCursor(by: bytesPerRow)
        case .pageUp: buffer.moveCursor(by: -bytesPerRow * 20)
        case .pageDown: buffer.moveCursor(by: bytesPerRow * 20)
        case .home: buffer.setCursor(0)
        case .end: buffer.setCursor(buffer.count - 1)
        case .tab: buffer.toggleColumn()
        default:
            guard let character = press.characters.first, press.characters.count == 1 else { return .ignored }
            let typed = buffer.column == .hex ? buffer.typeHexDigit(character) : buffer.typeCharacter(character)
            return typed ? .handled : .ignored
        }
        return .handled
    }

    private func isHighlighted(_ index: Int) -> Bool {
        guard let highlight else { return false }
        return index >= highlight.offset && index < highlight.offset + highlight.length
    }

    /// Colors one byte's hex or ASCII part: cursor, search match, changed byte.
    private func styled(_ string: String, index: Int, column: HexEditBuffer.Column) -> AttributedString {
        var part = AttributedString(string)
        if editing && index == buffer.cursor {
            part.backgroundColor = column == buffer.column ? .accentColor : .accentColor.opacity(0.3)
            if column == buffer.column { part.foregroundColor = .white }
            if column == .hex && buffer.pendingLowNibble { part.underlineStyle = .single }
            return part
        }
        if isHighlighted(index) {
            part.backgroundColor = .yellow
            part.foregroundColor = .black
        }
        if buffer.isChanged(index) {
            part.foregroundColor = .red
        }
        return part
    }

    private func line(for row: Int) -> AttributedString {
#if DEBUG
        didFormatRow?(row)
#endif
        let start = row * bytesPerRow
        let end = min(start + bytesPerRow, buffer.count)
        var hex = AttributedString()
        var ascii = AttributedString()
        for index in start..<end {
            let byte = buffer.byte(at: index)
            hex += styled(String(format: "%02X", byte), index: index, column: .hex)
            var gap = AttributedString(index - start == 7 ? "  " : " ")   // gap after 8 bytes
            if isHighlighted(index), isHighlighted(index + 1), index + 1 < end {
                gap.backgroundColor = .yellow   // one continuous mark across the match
            }
            hex += gap
            let character = (byte >= 0x20 && byte < 0x7F) ? String(UnicodeScalar(byte)) : "."
            ascii += styled(character, index: index, column: .ascii)
        }
        let missing = bytesPerRow - (end - start)
        if missing > 0 {
            hex += AttributedString(String(repeating: " ", count: missing * 3 + (end - start <= 7 ? 1 : 0)))
        }
        var result = AttributedString(HexLayout.offsetPrefix(start))
        result += hex
        result += AttributedString("|")
        result += ascii
        result += AttributedString("|")
        return result
    }
}

/// One line of the hex dump.
///
/// Its inputs are plain values (the styled line and the mode). The lazy stack therefore
/// redraws it whenever the cursor, the changes or the mode differ.
private struct HexRow: View, Equatable {
    let line: AttributedString
    let editing: Bool
    let fontSize: CGFloat
    let onTap: (CGFloat) -> Void

    var body: some View {
        let text = Text(line)
            .font(.system(size: fontSize, design: .monospaced))
            .fixedSize(horizontal: true, vertical: false)
        if editing {
            text.simultaneousGesture(SpatialTapGesture().onEnded { value in onTap(value.location.x) })
        } else {
            text.textSelection(.enabled)
        }
    }

    static func == (lhs: HexRow, rhs: HexRow) -> Bool {
        lhs.line == rhs.line && lhs.editing == rhs.editing && lhs.fontSize == rhs.fontSize
    }
}

/// A scroll-to-ID on a SwiftUI lazy stack can enumerate every preceding row.
/// Keep only the scroller's document geometry proportional to the file size.
/// The hosted SwiftUI subtree, the number of byte reads and every jump stay
/// bounded by the viewport, including when a match is several GiB away.
private struct HexViewport: NSViewRepresentable {
    let rowCount: Int
    let cursor: Int?
    let cursorRevision: UInt
    let match: HexSearch.Match?
    let characterWidth: CGFloat
    let row: (Int) -> HexRow

    func makeNSView(context: Context) -> HexScrollView { HexScrollView() }
    func updateNSView(_ scroll: HexScrollView, context: Context) { scroll.update(self) }
    static func dismantleNSView(_ scroll: HexScrollView, coordinator: ()) { scroll.detach() }

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private struct Rows: View {
        let range: Range<Int>
        let row: (Int) -> HexRow

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(range, id: \.self) { index in
                    row(index).frame(height: HexScrollView.rowHeight)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    final class HexScrollView: NSScrollView {
        static let rowHeight: CGFloat = 18
        private let inset: CGFloat = 10
        private let document = Document()
        private var page: NSHostingView<Rows>?
        private var data: HexViewport?
        private var pending: (index: Int, center: Bool)?
        private var drawingRows = false

        init() {
            super.init(frame: .zero)
            drawsBackground = false
            hasVerticalScroller = true
            hasHorizontalScroller = true
            autohidesScrollers = true
            verticalLineScroll = Self.rowHeight
            documentView = document
        }

        required init?(coder: NSCoder) { nil }

        func detach() {
            data = nil
            page?.removeFromSuperview()
            page = nil
        }

        func update(_ next: HexViewport) {
            if let match = next.match, match != data?.match, next.cursor == nil || data != nil {
                pending = (match.offset / HexLayout.bytesPerRow, true)
            } else if let cursor = next.cursor, cursor != data?.cursor || next.cursorRevision != data?.cursorRevision {
                pending = (cursor / HexLayout.bytesPerRow, false)
            }
            data = next
            refreshRows(force: true)
        }

        override func layout() {
            super.layout()
            refreshRows(force: false)
        }

        override func reflectScrolledClipView(_ clip: NSClipView) {
            super.reflectScrolledClipView(clip)
            refreshRows(force: false)
        }

        private func refreshRows(force: Bool) {
            guard !drawingRows, let data, contentSize.height > 0, contentSize.width > 0 else { return }
            drawingRows = true
            defer { drawingRows = false }
            let height = Self.rowHeight
            let digits = HexLayout.offsetPrefix(max(0, data.rowCount - 1) * HexLayout.bytesPerRow).count
            // Per byte: two hex characters, a space and one ASCII character.
            // Add one group separator and the two bars around the ASCII column.
            let columns = digits + HexLayout.bytesPerRow * 4 + 3
            let width = ceil(CGFloat(columns) * data.characterWidth)
            let size = NSSize(width: max(contentSize.width, width + inset * 2),
                              height: max(contentSize.height, CGFloat(data.rowCount) * height + inset * 2))
            if document.frame.size != size { document.setFrameSize(size) }
            if let pending {
                reveal(pending.index, centered: pending.center)
                self.pending = nil
            }
            let visible = contentView.bounds
            let first = min(data.rowCount, max(0, Int(floor((visible.minY - inset) / height)) - 3))
            let end = max(first, min(data.rowCount, Int(ceil((visible.maxY - inset) / height)) + 3))
            let range = first..<end
            let frame = NSRect(x: inset, y: inset + CGFloat(first) * height, width: width,
                               height: CGFloat(range.count) * height)
            if let page {
                if page.frame != frame { page.frame = frame }
                if force || page.rootView.range != range {
                    page.rootView = Rows(range: range, row: data.row)
                }
            } else {
                let host = NSHostingView(rootView: Rows(range: range, row: data.row))
                host.sizingOptions = []
                host.frame = frame
                document.addSubview(host)
                page = host
            }
        }

        private func reveal(_ index: Int, centered: Bool) {
            let visible = contentView.bounds
            let top = CGFloat(index) * Self.rowHeight + inset
            let bottom = top + Self.rowHeight
            var point = visible.origin
            if centered {
                point.y = top + (Self.rowHeight - visible.height) / 2
            } else if top < visible.minY {
                point.y = top - inset
            } else if bottom > visible.maxY {
                point.y = bottom + inset - visible.height
            } else {
                return
            }
            point.y = min(max(0, point.y), max(0, document.frame.height - visible.height))
            contentView.scroll(to: point)
            reflectScrolledClipView(contentView)
        }
    }
}
