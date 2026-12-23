import AppKit

/// Row view that paints the cursor and mark backgrounds, the List bands and the drop feedback.
///
/// It draws rounded "pills" instead of using `selectionHighlightStyle`.
final class CommanderRowView: NSTableRowView {
    var isCursor = false { didSet { needsDisplay = true } }
    var isMarked = false { didSet { needsDisplay = true } }
    var isActivePanel = false { didSet { needsDisplay = true } }
    /// Finder-style alternating row banding (active only in the list view).
    var alternating = false { didSet { needsDisplay = true } }
    /// Odd rows get the subtle band (even ones stay transparent).
    var isOddRow = false { didSet { needsDisplay = true } }
    /// Drop-target outline colour: orange for a ⌘ move, accent for a copy.
    var dropIsMove = false { didSet { needsDisplay = true } }

    /// Subtle band color, like the Finder's alternating rows: lighter in Dark Mode, darker in Light Mode.
    ///
    /// It is translucent, so the active-panel tint shows through.
    private static let bandColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark ? NSColor(white: 1, alpha: 0.045) : NSColor(white: 0, alpha: 0.045)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        // Alternating band FIRST (sits below any cursor/selection fill).
        if alternating && isOddRow {
            Self.bandColor.setFill()
            bounds.fill()
        }
        // Cursor and mark pills appear only in the active panel, so exactly
        // one cursor bar is visible. The inactive panel keeps only the band;
        // its marks still show in the name style (`NameCellView.applyMarkedStyle`).
        guard isActivePanel, isCursor || isMarked else { return }

        let fillRect = pillRect()
        // Cursor and marks differ by hue, not by opacity: two blues are hard
        // to tell apart, and a cursor would hide a mark under it.
        //   cursor          -> accent pill
        //   marked          -> amber pill (fixed systemOrange, not the accent
        //                      color, so the difference survives an orange
        //                      system accent)
        //   cursor + marked -> amber pill with an accent border, so both
        //                      states stay readable (common right after a
        //                      directory comparison and F5)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 7, yRadius: 7)
        if isMarked {
            NSColor.systemOrange.withAlphaComponent(0.28).setFill()
            fillPath.fill()
            if isCursor {
                let borderRect = fillRect.insetBy(dx: 1, dy: 1)
                let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 6, yRadius: 6)
                borderPath.lineWidth = 2
                NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
                borderPath.stroke()
            }
        } else {
            NSColor.controlAccentColor.withAlphaComponent(0.62).setFill()
            fillPath.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) { }

    /// Feedback on a folder row under a file drag: a pill outline, orange for a ⌘ move, accent for a copy.
    ///
    /// Drawn in either panel while the table sets `isTargetForDropOperation`.
    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        let rect = pillRect().insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        let color = dropIsMove ? NSColor.systemOrange : NSColor.controlAccentColor
        color.withAlphaComponent(0.18).setFill()
        path.fill()
        path.lineWidth = 2
        color.setStroke()
        path.stroke()
    }

    /// Finder-like rounded "pill" rectangle, inset on both sides.
    ///
    /// The right edge is clamped to the visible width of the clip view. The row
    /// itself can be wider, up to behind the scroller, which would clip the
    /// right rounded corner. The pill ends 2 pt before the visible edge, so it
    /// still covers the text of the last column.
    private func pillRect() -> NSRect {
        let visibleRight: CGFloat = {
            guard let clip = enclosingScrollView?.contentView else { return bounds.maxX }
            return min(bounds.maxX, convert(clip.bounds, from: clip).maxX)
        }()
        let leftX = bounds.minX + 6
        let rightX = visibleRight - 2
        return NSRect(x: leftX, y: bounds.minY + 1,
                      width: max(0, rightX - leftX), height: bounds.height - 2)
    }
}

/// Returns the full text as a tooltip when `field` does not show all of it, else `nil`.
///
/// Two causes count: truncation by the column width (AppKit's exact
/// `expansionFrame` test) and clipping at the visible edge of the scroll view
/// (e.g. the last column at the window edge).
///
/// Deliberately a classic tooltip, not an expansion tooltip: the latter draws
/// the full row to the right and gets clipped at the window edge in the last
/// column. The classic tooltip appears at the pointer and stays fully visible.
private func truncationTooltip(for field: NSTextField, in scrollView: NSScrollView?) -> String? {
    let text = field.stringValue
    // > 16: skip early layout passes before the real layout (bounds ~4 pt);
    // otherwise every cell would briefly get a tooltip.
    guard !text.isEmpty, field.bounds.width > 16 else { return nil }
    // 1) Column-width truncation: AppKit's own, exact test.
    if let cell = field.cell,
       !cell.expansionFrame(withFrame: field.bounds, in: field).isEmpty {
        return text
    }
    // 2) Clipping at the visible edge: visible field width < rendered text width.
    if let clip = scrollView?.contentView {
        let fieldInClip = field.convert(field.bounds, to: clip)
        let visibleWidth = fieldInClip.intersection(clip.bounds).width
        let font = field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
        if textWidth > visibleWidth + 2 { return text }
    }
    return nil
}

/// Cell of the Name column: icon, name, an optional "hidden" badge and the compare dot.
///
/// Tooltip: the full path for recursive search results, otherwise the name
/// when it is truncated or clipped (see `truncationTooltip`).
final class NameCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let pathField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")
    /// Compare marker: a small colored dot left of the icon, shown for differences found by a directory comparison.
    private let compareDot = NSView()
    /// Icon size constraints; `configure` sets them from the density's `iconSize`.
    private var iconWidthConstraint: NSLayoutConstraint!
    private var iconHeightConstraint: NSLayoutConstraint!
    /// Full path of a recursive search result, shown as the tooltip even when nothing is truncated.
    ///
    /// `nil` for other items.
    private var stickyToolTip: String?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.font = .systemFont(ofSize: NSFont.systemFontSize)
        pathField.translatesAutoresizingMaskIntoConstraints = false
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.font = .systemFont(ofSize: 10)
        pathField.textColor = .secondaryLabelColor
        pathField.isHidden = true
        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeField.font = .systemFont(ofSize: 10, weight: .medium)
        badgeField.textColor = .secondaryLabelColor
        badgeField.isHidden = true

        compareDot.translatesAutoresizingMaskIntoConstraints = false
        compareDot.wantsLayer = true
        compareDot.layer?.cornerRadius = 3   // 6 pt diameter
        compareDot.isHidden = true

        addSubview(iconView)
        addSubview(nameField)
        addSubview(pathField)
        addSubview(badgeField)
        addSubview(compareDot)
        imageView = iconView
        textField = nameField
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badgeField.setContentCompressionResistancePriority(.required, for: .horizontal)

        iconWidthConstraint = iconView.widthAnchor.constraint(equalToConstant: 16)
        iconHeightConstraint = iconView.heightAnchor.constraint(equalToConstant: 16)

        NSLayoutConstraint.activate([
            // Compare dot to the left of the icon, 6×6 pt, vertically centered.
            compareDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            compareDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            compareDot.widthAnchor.constraint(equalToConstant: 6),
            compareDot.heightAnchor.constraint(equalToConstant: 6),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidthConstraint,
            iconHeightConstraint,

            nameField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            // Center the name vertically, like the icon and the detail columns.
            // Pinned to the top, it would sit too high in the taller List rows.
            // The second-line path field is always hidden (search results show
            // the path as a tooltip), so centerY is enough.
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),

            pathField.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            pathField.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: -1),
            pathField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),

            badgeField.leadingAnchor.constraint(equalTo: nameField.trailingAnchor, constant: 8),
            badgeField.centerYAnchor.constraint(equalTo: nameField.centerYAnchor),
            badgeField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6)
        ])
    }

    /// Amber name color for marked items; marked names are also semibold.
    ///
    /// The semibold weight encodes the mark independently of color, next to
    /// the amber row fill. That helps color-blind users and poor viewing
    /// conditions. Darker amber in Light Mode gives contrast on the pale fill;
    /// Dark Mode uses a light amber.
    private static let markedNameColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.98, green: 0.78, blue: 0.46, alpha: 1)
            : NSColor(red: 0.52, green: 0.31, blue: 0.04, alpha: 1)
    }

    /// Configures the cell for `item` with the density's icon and font size.
    func configure(item: FileItem,
                   compareStatus: CompareStatus? = nil,
                   iconSize: CGFloat = 16,
                   nameFontSize: CGFloat = NSFont.systemFontSize,
                   isMarked: Bool = false) {
        iconView.image = item.systemIcon
        // Adjust icon size + font size to the table density (standard
        // vs. larger Finder list). Write constraints only on a real change,
        // so auto-layout isn't invalidated unnecessarily.
        if iconWidthConstraint.constant != iconSize {
            iconWidthConstraint.constant = iconSize
            iconHeightConstraint.constant = iconSize
        }
        // Accessibility can query a reused field before its next layout.
        // Equal display names can still refer to different search results.
        let path = item.isRecursiveSearchResult ? item.url.path : nil
        if stickyToolTip != path || nameField.stringValue != item.displayName {
            stickyToolTip = path
            if nameField.toolTip != path { nameField.toolTip = path }
            needsLayout = true
        }
        nameField.stringValue = item.displayName
        applyMarkedStyle(isMarked, isHidden: item.isHidden, nameFontSize: nameFontSize)

        toolTip = nil

        pathField.stringValue = ""
        pathField.isHidden = true

        badgeField.stringValue = item.isHidden && !item.isParentEntry ? String(localized: "hidden") : ""
        badgeField.isHidden = badgeField.stringValue.isEmpty

        // Compare dot (see `CompareStatus`):
        //  green: only in this panel
        //  yellow: in both panels, but different (kind, size or SHA-256)
        //  orange: could not verify; not selected. No dot: identical, or no comparison.
        if let status = compareStatus, status.needsMarker {
            compareDot.isHidden = false
            compareDot.toolTip = status.markerDescription
            compareDot.layer?.backgroundColor = Self.color(for: status).cgColor
        } else {
            compareDot.isHidden = true
        }

        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 0
        layer?.borderColor = nil
        layer?.cornerRadius = 0
    }

    /// Restyles only the marked state (font weight and name color).
    ///
    /// Called on selection changes without a full reconfigure. The hidden-file
    /// style wins over the mark color: a hidden marked file stays muted.
    func applyMarkedStyle(_ isMarked: Bool, isHidden: Bool, nameFontSize: CGFloat) {
        let desired = NSFont.systemFont(ofSize: nameFontSize,
                                        weight: isMarked ? .semibold : .regular)
        if nameField.font != desired {
            nameField.font = desired
        }
        nameField.textColor = isHidden
            ? .secondaryLabelColor
            : (isMarked ? Self.markedNameColor : .labelColor)
    }

    private static func color(for status: CompareStatus) -> NSColor {
        switch status {
        case .onlyHere:          return .systemGreen
        case .differentContent:  return .systemYellow
        case .unverified:        return .systemOrange
        case .identical:         return .clear
        }
    }

    override func layout() {
        super.layout()
        // Full path for search results, otherwise only when truncated or
        // clipped. Write only on a change: every write re-registers the
        // tooltip area and restarts the NSToolTipManager delay.
        let needed = stickyToolTip ?? truncationTooltip(for: nameField, in: enclosingScrollView)
        if nameField.toolTip != needed { nameField.toolTip = needed }
    }
}

/// Cell of the Size, Date Modified and Kind columns: one monospaced label.
///
/// The label truncates at the tail when narrow; the full value then appears
/// as a tooltip.
final class TextCellView: NSTableCellView {
    private let field = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        field.translatesAutoresizingMaskIntoConstraints = false
        field.lineBreakMode = .byTruncatingTail
        field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            field.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(text: String, alignment: NSTextAlignment, isMuted: Bool,
                   fontSize: CGFloat = NSFont.smallSystemFontSize) {
        // Adjust the font size to the table density (Standard small, List
        // larger). Only write on an actual change.
        if (field.font?.pointSize ?? 0) != fontSize {
            field.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        // Discard the previous row's help even if layout is deferred.
        if field.stringValue != text, field.toolTip != nil {
            field.toolTip = nil
            needsLayout = true
        }
        field.stringValue = text
        field.alignment = alignment
        field.textColor = isMuted ? .secondaryLabelColor : .labelColor
        // The tooltip is computed in layout() (truncation depends on the final
        // column width). The cell itself carries no tooltip.
        toolTip = nil
    }

    override func layout() {
        super.layout()
        // Write only on a change (see `NameCellView.layout()`).
        let needed = truncationTooltip(for: field, in: enclosingScrollView)
        if field.toolTip != needed { field.toolTip = needed }
    }
}
