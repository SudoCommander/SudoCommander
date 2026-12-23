// Scroll-view geometry of the file table: column fitting on resize and the
// visible row count for Page ↑/↓ (split out of NativeFileTableView.swift,
// file split).
import AppKit

extension NativeFileTableView.Coordinator {
    /// Refits the columns, keeps the cursor visible and reports the visible row count after a frame change.
    @objc func scrollViewFrameDidChange(_ notification: Notification) {
        guard let scrollView = notification.object as? NSScrollView else { return }
        fitColumnsToVisibleWidth(in: scrollView)
        scrollCursorIntoViewIfNeeded()
        reportVisibleRows(in: scrollView)
    }

    /// Rows that fit into the clip view — the panel's Page ↑/↓ distance.
    func reportVisibleRows(in scrollView: NSScrollView) {
        guard let tableView else { return }
        // The clip view runs under the header strip; the scroll view keeps the
        // rows out of it with the clip's top inset (the header height). Rows are
        // drawn at the density's height, not at `tableView.rowHeight` (never set).
        let clip = scrollView.contentView
        let rows = NativeFileTableView.visibleRowCount(
            clipHeight: clip.bounds.height, headerHeight: clip.contentInsets.top,
            rowHeight: parent.density.rowHeight + tableView.intercellSpacing.height)
        parent.onVisibleRowsChange?(rows)
    }
}

extension NativeFileTableView {
    /// Rows that fit completely into the clip view below the header — at least 1.
    static func visibleRowCount(clipHeight: CGFloat, headerHeight: CGFloat, rowHeight: CGFloat) -> Int {
        guard rowHeight > 0 else { return 1 }
        let rows = ((clipHeight - headerHeight) / rowHeight).rounded(.down)
        return rows.isFinite ? max(1, Int(rows)) : 1
    }
}
