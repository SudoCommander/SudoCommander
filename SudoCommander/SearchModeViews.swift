import SwiftUI

/// Compact icon toggle next to the search field.
///
/// Each state has its own symbol and tooltip. The state that widens the search
/// ("Content", "Subfolders") is accent-highlighted.
private struct SearchIconToggle: View {
    let symbol: String
    let highlighted: Bool
    let help: String
    let accessibilityLabel: String
    var enabled = true
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
                .foregroundStyle(highlighted ? Color.themeAccentText : Color.themeInfoText)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 3)
        .padding(.vertical, 4)
        .background(highlighted ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(highlighted ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.18), lineWidth: 1))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Search-mode toggle between "Name" and "Content".
///
/// "Name" (symbol Aa, the default) searches file names. "Content" (document with
/// magnifier) searches inside the files (see `PanelViewModel.effectiveSearchQuery`).
struct SearchModeToggle: View {
    let inContent: Bool
    /// `false` in server and archive panels — the content search is local only.
    let enabled: Bool
    let onToggle: () -> Void

    var body: some View {
        SearchIconToggle(
            symbol: inContent ? "doc.text.magnifyingglass" : "textformat",
            highlighted: inContent,
            help: helpText,
            accessibilityLabel: inContent ? String(localized: "Content") : String(localized: "Name"),
            enabled: enabled,
            onToggle: onToggle)
    }

    private var helpText: String {
        if !enabled { return String(localized: "Content search works in local folders only") }
        return inContent
            ? String(localized: "Searching file contents — click to search file names")
            : String(localized: "Searching file names — click to search file contents (⌥F7)")
    }
}

/// Search-scope toggle: this folder alone, or this folder with all subfolders.
///
/// A folder symbol stands for this folder alone. An indented list stands for all
/// subfolders too, the default.
struct SubfolderToggle: View {
    let includesSubfolders: Bool
    let enabled: Bool
    let onToggle: () -> Void

    private var helpText: String {
        if !enabled { return String(localized: "Filters only the entries in the current folder") }
        return includesSubfolders
            ? String(localized: "Searching this folder and all subfolders — click to search this folder only")
            : String(localized: "Searching this folder only — click to include subfolders")
    }

    var body: some View {
        let recursive = enabled && includesSubfolders
        SearchIconToggle(
            symbol: recursive ? "list.bullet.indent" : "folder",
            highlighted: recursive,
            help: helpText,
            accessibilityLabel: recursive ? String(localized: "Subfolders") : String(localized: "Folder"),
            enabled: enabled,
            onToggle: onToggle)
    }
}

/// Shown under an empty result of a name search: offers the content search.
struct ContentSearchSuggestion: View {
    let onSearchContents: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("No names found")
                .foregroundStyle(Color.themeInfoText)
            Button(action: onSearchContents) {
                Label("Search contents instead (⌥F7)", systemImage: "doc.text.magnifyingglass")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(.bottom, 16)
    }
}

extension SearchProgressSnapshot {
    var checkedText: String {
        if searchesContents {
            if let totalFiles, totalFiles > 0 {
                if totalFiles == 1 { return String(localized: "\(filesChecked) of 1 file checked") }
                return String(localized: "\(filesChecked) of \(totalFiles) files checked")
            }
            return String(localized: "\(filesChecked) files checked")
        }
        if engine == .spotlight { return String(localized: "Spotlight") }
        return String(localized: "\(entriesChecked) entries checked")
    }

    var timeTaken: String {
        let duration = elapsed.formatted(.number.precision(.fractionLength(1)))
        return elapsed < 0.1 ? String(localized: "under 0.1 s") : String(localized: "\(duration) s")
    }

    func status(matches: Int) -> String {
        let hits = String(localized: "\(matches) matches")
        return [hits, checkedText, timeTaken].joined(separator: " · ")
    }
}

/// A transient row between the search field and the list, never over the results.
struct SearchProgressStrip: View {
    let progress: SearchProgressSnapshot
    let root: URL
    let matches: Int
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: progress.searchesContents ? "doc.text.magnifyingglass" : "magnifyingglass")
                .foregroundStyle(Color.themeAccentText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(progress.checkedText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    Text(verbatim: "·").foregroundStyle(.secondary)
                    Text("\(matches) matches")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.themeAccentText)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    Text(verbatim: progress.clock)
                        .foregroundStyle(Color.themeInfoText)
                        .accessibilityLabel("Elapsed time")
                        .accessibilityValue(Text(verbatim: progress.clock))
                        .fixedSize()
                }
                .monospacedDigit()
                HStack(spacing: 8) {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .frame(width: 92)
                            .accessibilityLabel("File contents checked")
                        Text(verbatim: "\(Int(fraction * 100))%")
                            .monospacedDigit()
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                    location
                }
                .font(.caption)
            }
            Button(action: onStop) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 17))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.themeAccentText)
            .accessibilityLabel("Stop Search")
            .help("Stop the search and keep the results (Esc)")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.07))
    }

    @ViewBuilder private var location: some View {
        let path = progress.displayPath(root: root)
        if progress.waitingForNetwork {
            Text("Waiting for the network drive …")
                .foregroundStyle(Color.themeWarningText)
                .help(Text(verbatim: path))
        } else {
            if progress.engine == .spotlight && progress.searchesContents {
                Text("Spotlight")
                    .foregroundStyle(Color.themeInfoText)
            } else if progress.searchesContents && progress.totalFiles == nil && progress.entriesChecked > 0 {
                Text("\(progress.entriesChecked) entries checked")
                    .foregroundStyle(Color.themeInfoText)
                    .monospacedDigit()
            }
            Text(verbatim: path)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(Color.themeInfoText)
                .help(Text(verbatim: path))
        }
    }
}

/// Keep room for the selection and any warnings in a narrow panel.
struct SearchResultSummary: View {
    let progress: SearchProgressSnapshot
    let matches: Int

    var body: some View {
        let summary = progress.status(matches: matches)
        ViewThatFits(in: .horizontal) {
            Text(verbatim: summary).fixedSize()
            Text("\(matches) matches")
        }
        .help(Text(verbatim: summary))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: summary))
    }
}
