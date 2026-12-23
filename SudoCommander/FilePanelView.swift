import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// One file panel: tab bar, control strip, file list (table or tiles) and status line.
///
/// A click activates the panel. The search field has its own focus state; all
/// other keyboard input goes through `KeyEventCatcher`.
struct FilePanelView: View {
    @EnvironmentObject private var appModel: AppViewModel
    @FocusState private var isSearchFocused: Bool
    let side: PanelSide
    @ObservedObject var viewModel: PanelViewModel

    /// Measured tab-bar widths: all tabs together vs. the visible scroll area.
    ///
    /// When the tabs overflow, a menu with all tabs appears next to the "+".
    @State private var tabsContentWidth: CGFloat = 0
    @State private var tabsVisibleWidth: CGFloat = 0
    private var tabsOverflow: Bool { tabsContentWidth > tabsVisibleWidth + 1 }

    /// Whether the column navigator popover (ADR 0005) is open for this panel.
    @State private var showColumnNavigator = false
    @State private var compactControls = false

    private var isActive: Bool { appModel.activeSide == side }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
                .onboardingAnchor(side == .left ? .tabBar : nil)
            Divider()
            pathBar
            Divider()
            if viewModel.isSearchingRecursively, let progress = viewModel.searchProgress {
                SearchProgressStrip(progress: progress, root: viewModel.currentURL, matches: viewModel.visibleObjectCount) {
                    appModel.panelCommand {
                        guard viewModel.isSearchingRecursively else { return }
                        appModel.activate(side)
                        appModel.escapeSearch(on: viewModel)
                    }
                }
                Divider()
            }
            fileList
                .overlay(alignment: .bottom) {
                    if viewModel.suggestsContentSearch {
                        ContentSearchSuggestion {
                            appModel.activate(side)
                            viewModel.searchInContent = true
                        }
                    }
                }
                .onboardingAnchor(side == .left ? .fileList : nil)
            Divider()
            panelStatus
        }
        .background(isActive ? Color.accentColor.opacity(0.08) : Color.clear)
        .padding(5)
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { compactControls = $0 }
        .onTapGesture {
            appModel.activate(side)
        }
        .onChange(of: viewModel.searchFocusRequest) {
            appModel.activate(side)
            isSearchFocused = true
        }
        // Search start: put the cursor on "..". The first ↓ then selects the
        // first hit instead of an old cursor entry that happens to be visible.
        .onChange(of: isSearchFocused) { _, focused in
            if focused {
                viewModel.moveCursorToParentEntry()
            } else {
                viewModel.cancelPendingParentCursor()
            }
        }
        // While typing, the cursor stays on "..". Otherwise the query rebuild
        // (preserveCursor: false) would put it on the first hit at every
        // keystroke. Only ↓ moves it to the first hit.
        .onChange(of: viewModel.searchQuery) { _, _ in
            if isSearchFocused {
                viewModel.moveCursorToParentEntry()
            }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(viewModel.tabs) { tab in
                            tabButton(tab)
                                .id(tab.id)
                        }
                        // Drop zone behind the last tab. Only here can a tab move
                        // to the end: the reorder inserts before the hovered tab.
                        // Fixed height, because Color.clear would otherwise grow
                        // vertically and bloat the tab bar (26 ≈ tab height).
                        Color.clear
                            .frame(width: 40, height: 26)
                            .contentShape(Rectangle())
                            .dropDestination(for: PanelTabTransfer.self) { tabs, _ in
                                reorderDroppedTabs(tabs, before: nil)
                            }
                    }
                    .padding(.leading, 6)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: TabBarWidthKey.self,
                                               value: ["content": geo.size.width])
                    })
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: TabBarWidthKey.self,
                                           value: ["visible": geo.size.width])
                })
                // Keep the active tab visible: after a switch (also from the
                // overflow menu), at launch with restored tabs, after a new
                // tab, and when the bar narrows (window resized, overflow ⌄).
                .onChange(of: viewModel.activeTabID) { _, newID in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(newID)
                    }
                }
                .onAppear {
                    // After the first layout pass, when the widths are known.
                    DispatchQueue.main.async { proxy.scrollTo(viewModel.activeTabID) }
                }
                .onChange(of: viewModel.tabs.count) { _, _ in
                    proxy.scrollTo(viewModel.activeTabID)
                }
                .onChange(of: tabsVisibleWidth) { _, _ in
                    proxy.scrollTo(viewModel.activeTabID)
                }
            }
            .onPreferenceChange(TabBarWidthKey.self) { widths in
                tabsContentWidth = widths["content"] ?? tabsContentWidth
                tabsVisibleWidth = widths["visible"] ?? tabsVisibleWidth
            }

            // Overflow menu: only visible when not all tabs fit in the
            // bar. Lists all tabs, the active one with a checkmark.
            if tabsOverflow {
                TabOverflowPopUpButton(tabs: viewModel.tabs,
                                       activeTabID: viewModel.activeTabID) { id in
                    appModel.activate(side)
                    viewModel.switchToTab(id)
                }
                .frame(width: 22, height: 26)
                .help("Show All Tabs")
            }

            Button {
                appModel.activate(side)
                viewModel.addTab()
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Tab")
            .help("Open a new tab with the current folder (⌘T)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(isActive ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05))
    }

    func tabButton(_ tab: FilePanelTab) -> some View {
        let isSelected = tab.id == viewModel.activeTabID
        return HStack(spacing: 5) {
            Button {
                appModel.activate(side)
                viewModel.switchToTab(tab.id)
            } label: {
                Text(tab.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 150)
            }
            .buttonStyle(.plain)

            Button {
                appModel.activate(side)
                viewModel.closeTab(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.tabs.count <= 1)
            .opacity(viewModel.tabs.count <= 1 ? 0.35 : 1.0)
            .accessibilityLabel("Close Tab")
            .help("Close Tab (⌘W)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isSelected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
        )
        // Keep the system drag preview. Starting a drag activates the panel; only a drop changes tab order.
        .onDrag {
            appModel.activate(side)
            return tab.dragProvider(in: viewModel.tabDragScope)
        }
        .dropDestination(for: PanelTabTransfer.self) { tabs, _ in
            reorderDroppedTabs(tabs, before: tab.id)
        }
    }

    private func reorderDroppedTabs(_ tabs: [PanelTabTransfer], before target: FilePanelTab.ID?) -> Bool {
        withAnimation(.easeInOut(duration: 0.18)) {
            PanelTabTransfer.apply(tabs, to: viewModel, before: target)
        }
    }

    /// Control strip under the tab bar.
    ///
    /// It holds back/forward, the column navigator, Places, the free-space
    /// label, the path-mirror button and the search group. The path itself is
    /// in the window's title bar (`PathBreadcrumb`).
    private var pathBar: some View {
        // A second row leaves all search and comparison controls reachable
        // in a narrow split. AnyLayout preserves search focus and the draft.
        let layout = compactControls ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            navigationControls
            searchField
                // Priority in the path bar too: the search group takes its room
                // before the free-space label shortens.
                .layoutPriority(1)
                .onboardingAnchor(side == .left ? .search : nil)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(isActive ? Color.accentColor.opacity(0.13) : Color.secondary.opacity(0.06))
    }

    private var navigationControls: some View {
        HStack(spacing: 6) {
            navigationButtons

            columnNavigatorButton

            PlacesMenu(
                store: appModel.systemPlaces,
                side: side,
                openToken: side == .left ? appModel.leftPlacesToken : appModel.rightPlacesToken,
                onSelect: { url in
                    appModel.activate(side)
                    if RemoteLocation.isRemote(url), let host = RemoteLocation.endpoint(for: url) {
                        // Server entry: resolve home + connect.
                        let path = RemoteLocation.remotePath(for: url)
                        appModel.openRemote(host: host, path: path.isEmpty ? nil : path, side: side)
                    } else {
                        viewModel.navigate(to: url)
                    }
                },
                onConnectServer: {
                    appModel.activate(side)
                    appModel.requestConnectServer()
                },
                onEject: { url in
                    appModel.ejectVolume(url)
                }
            )
            .onboardingAnchor(side == .left ? .places : nil)

            DiskSpaceIndicator(url: viewModel.currentURL)

            // The spacer pushes the path-mirror button and the search group to
            // the right in a wide panel. In a narrow panel it collapses to 0, so
            // back/forward stay left and the search toggles right, all visible.
            Spacer(minLength: 0)

            Button {
                appModel.activate(side)
                appModel.mirrorPath(from: side)
            } label: {
                Image(systemName: side == .left
                    ? "rectangle.righthalf.inset.filled.arrow.right"
                    : "rectangle.lefthalf.inset.filled.arrow.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 24)
                    .contentShape(Rectangle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor.opacity(0.4), lineWidth: 1)
            )
            .accessibilityLabel(side == .left ? Text("Open Left Folder on the Right") : Text("Open Right Folder on the Left"))
            .help(side == .left
                ? "Copy path to the right panel (⌘⇧P)"
                : "Copy path to the left panel (⌘⇧P)")
        }
    }

    /// Button that opens the column navigator popover (ADR 0005) for quick deep navigation.
    ///
    /// Landing (double-click, Enter or "Go here") sets the panel's folder. The
    /// navigator reads the local file system (`NSBrowser`, `FileManager`), so
    /// the button is disabled for remote and archive folders.
    private var columnNavigatorButton: some View {
        Button {
            appModel.activate(side)
            showColumnNavigator = true
        } label: {
            Image(systemName: "rectangle.split.3x1")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRemote || viewModel.isInArchive)
        .accessibilityLabel("Column Navigator")
        .help("Browse folders (columns)")
        // Tour target: only the LEFT panel anchors, so the spotlight marks one
        // button instead of fighting over two identical frames.
        .onboardingAnchor(side == .left ? .columnNavigator : nil)
        .popover(isPresented: $showColumnNavigator, arrowEdge: .bottom) {
            ColumnNavigatorView(
                rootURL: viewModel.currentURL, showHidden: appModel.showHidden,
                onChoose: { url in
                    // The panel became remote or an archive meanwhile: just close.
                    guard !viewModel.isRemote, !viewModel.isInArchive else {
                        showColumnNavigator = false
                        return
                    }
                    // File selected → jump into its folder; folder → into it.
                    viewModel.navigate(to: ColumnBrowserView.landingTarget(for: url))
                    showColumnNavigator = false
                },
                onCancel: { showColumnNavigator = false }
            )
        }
        // If the panel becomes remote/archive (connection done, tab switch),
        // close the open popover — otherwise it operates on a stale
        // local tree.
        .onChange(of: viewModel.currentURL) { _, _ in
            if viewModel.isRemote || viewModel.isInArchive { showColumnNavigator = false }
        }
        .onChange(of: showColumnNavigator) { _, isOpen in
            appModel.setColumnNavigatorOpen(isOpen, for: side)
        }
        .onDisappear {
            if showColumnNavigator {
                showColumnNavigator = false
                appModel.setColumnNavigatorOpen(false, for: side)
            }
        }
    }

    private var navigationButtons: some View {
        HStack(spacing: 3) {
            Button {
                appModel.activate(side)
                viewModel.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoBack)
            .accessibilityLabel("Go Back")
            .help("Back to the previous folder (⌘←)")

            Button {
                appModel.activate(side)
                viewModel.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoForward)
            .accessibilityLabel("Go Forward")
            .help("Forward to the next folder (⌘→)")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(
                viewModel.usesContentSearchMode ? String(localized: "Search file contents") : String(localized: "Search"),
                text: Binding(
                    get: { viewModel.searchQuery },
                    set: { viewModel.searchQuery = $0 }
                )
            )
            .textFieldStyle(.plain)
            .focused($isSearchFocused)
            // The overlay catches clicks, but AppKit can still move keyboard
            // focus to either search field with Tab or Shift-Tab.
            .disabled(appModel.onboardingStepIndex != nil)
            // Flexible width: the field gets its room before the free-space
            // label (which then shortens or hides), up to a cap that still
            // leaves the label room in a wide panel. On narrow panels it
            // shrinks, so the toggles and the ✕ button stay visible.
            .frame(minWidth: 120, maxWidth: compactControls ? .infinity : 280)
            .layoutPriority(1)
            .help(viewModel.supportsContentAndSubfolderSearch
                  ? String(localized: "Search in the active panel (⌘F) · text:\"…\" or ⌥F7 searches file contents")
                  : String(localized: "Filters only the entries in the current folder"))
            .onSubmit {
                isSearchFocused = false
                appModel.focusCommander()
            }
            .onExitCommand {
                appModel.escapeSearch(on: viewModel)
                isSearchFocused = false
                appModel.focusCommander()
            }
            // ↓ leaves the search field for the filtered list. The cursor goes
            // to the first hit unless it already sits on a visible entry other
            // than "..". Focus returns to the commander for normal arrow keys.
            .onKeyPress(.downArrow) {
                guard isSearchFocused else { return .ignored }
                isSearchFocused = false
                appModel.activate(side)
                viewModel.ensureCursorOnVisibleItem()
                appModel.focusCommander()
                return .handled
            }

            SearchModeToggle(inContent: viewModel.usesContentSearchMode,
                             enabled: viewModel.supportsContentAndSubfolderSearch) {
                appModel.activate(side)
                viewModel.searchInContent.toggle()
            }

            // Subfolder toggle; on by default, stored per panel.
            SubfolderToggle(includesSubfolders: viewModel.searchIncludesSubfolders,
                            enabled: viewModel.supportsContentAndSubfolderSearch) {
                viewModel.toggleSubfolderSearch()
            }

            // ✕-Clear only visible when there is something to clear.
            if viewModel.isSearching {
                Button {
                    viewModel.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }

            if viewModel.isComparing {
                // Shown only while a directory comparison is active. The
                // markers are colored dots left of the icons, so no filter
                // toggle is needed.
                Button {
                    viewModel.clearCompareState()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Comparison")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            // Never let the label compress: in a narrow panel
                            // SwiftUI would otherwise squeeze it to ~1 character
                            // per line (vertical letter tower) and inflate the
                            // whole header row. The search field yields instead.
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(minHeight: 22)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                )
                .help("End comparison — removes all colored markers")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private var fileList: some View {
        ZStack {
            switch appModel.viewMode {
            case .standard:
                fileTable(density: .standard)
            case .list:
                fileTable(density: .comfortable)
            case .grid:
                fileGrid(for: appModel)
            }

            if viewModel.isLoading && !viewModel.isSearchingRecursively {
                ProgressView("Loading …")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else if let error = viewModel.errorMessage {
                Text(error)
                    .foregroundStyle(.red)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    /// Table view for the Standard (dense) and List (Finder-like) modes.
    ///
    /// Both use `NativeFileTableView`; only the `density` differs.
    private func fileTable(density: TableDensity) -> some View {
        NativeFileTableView(
            items: viewModel.items,
            density: density,
            columnResetToken: appModel.columnResetToken,
            columnSaveToken: appModel.columnSaveToken,
            cursorID: viewModel.cursorID,
            selection: viewModel.selection,
            folderSizes: viewModel.folderSizes,
            compareStatus: viewModel.compareStatus,
            compareStateGeneration: viewModel.compareStateGeneration,
            isActive: isActive,
            sortKey: viewModel.sortKey,
            sortAscending: viewModel.sortAscending,
            isInArchive: viewModel.isInArchive,
            isRemote: viewModel.isRemote,
            onVisibleRowsChange: { viewModel.visibleRowCount = $0 },
            onActivate: { appModel.activate(side) },
                onCursor: { viewModel.setCursor($0) },
                onSelection: { viewModel.setSelection($0) },
                onSort: { viewModel.setSort($0) },
                onDoubleClick: { viewModel.enter() },
                onContextTerminalHere: {
                    appModel.activate(side)
                    appModel.perform(.terminalHere)
                },
                devTools: appModel.installedDevTools,
                onContextOpenInTool: { toolID in
                    appModel.activate(side)
                    appModel.openInDevTool(id: toolID)
                },
                onContextRename: {
                    appModel.activate(side)
                    appModel.perform(.rename)
                },
                onContextCopyName: {
                    appModel.activate(side)
                    appModel.perform(.copyName)
                },
                onContextCopyNameAndPath: {
                    appModel.activate(side)
                    appModel.perform(.copyNameAndPath)
                },
                onContextRevealInFolder: {
                    appModel.activate(side)
                    appModel.perform(.revealInFolder)
                },
                onContextDuplicate: {
                    appModel.activate(side)
                    appModel.perform(.duplicate)
                },
                onContextRevealInFinder: {
                    appModel.activate(side)
                    appModel.perform(.revealInFinder)
                },
                onContextGetInfo: {
                    appModel.activate(side)
                    appModel.perform(.getInfo)
                },
                onContextCut: {
                    appModel.activate(side)
                    appModel.handleKey(.clipboardCut)
                },
                onContextCopy: {
                    appModel.activate(side)
                    appModel.handleKey(.clipboardCopy)
                },
                onContextPaste: {
                    appModel.activate(side)
                    appModel.handleKey(.clipboardPaste)
                },
                onContextDelete: {
                    appModel.activate(side)
                    appModel.perform(.trash)
                },
                onContextPackArchive: {
                    appModel.activate(side)
                    appModel.perform(.packArchive)
                },
                onContextExtractArchive: {
                    appModel.activate(side)
                    appModel.perform(.extractArchive)
                },
                onContextNewFolder: {
                    appModel.activate(side)
                    appModel.perform(.newFolder)
                },
                onContextNewFile: { template in
                    appModel.activate(side)
                    appModel.createFromTemplate(template)
                },
                onDropFiles: { urls, folder, move in
                    appModel.copyDroppedFiles(urls, to: side, folder: folder, move: move)
                }
            )
            // Own SwiftUI identity per density (= column-layout scope): a switch
            // between Standard and List re-creates the NSTableView (makeNSView).
            // A reused table would keep the old scope's columns, and a later
            // resize would be saved into the wrong scope.
            .id(density)
    }

    /// Tile view (icon grid, Finder style) on the same model as the table.
    ///
    /// Cursor and selection follow the table's rules, and the context menu has
    /// the table's commands except "Open With". Tiles only copy by drag, and a
    /// drop always goes into the current folder.
    func fileGrid(for appModel: AppViewModel) -> FileGridView {
        let tab = viewModel.activeTabID, folder = viewModel.currentURL
        return FileGridView(
            items: viewModel.items,
            sections: viewModel.gridSections,
            cursorID: viewModel.cursorID,
            selection: viewModel.selection,
            compareStatus: viewModel.compareStatus,
            isActive: appModel.activeSide == side,
            side: side,
            isInArchive: viewModel.isInArchive,
            isRemote: viewModel.isRemote,
            onActivate: { appModel.activate(side) },
            onReclaimKeyFocus: { appModel.focusCommander() },
            onCursor: { viewModel.setCursor($0) },
            onSelection: { viewModel.setSelection($0) },
            onPrepareContext: { clicked, marks in
                guard viewModel.activeTabID == tab,
                      viewModel.currentURL.absoluteString.utf8.elementsEqual(folder.absoluteString.utf8) else { return false }
                if let clicked {
                    guard !appModel.commandsBlockedBySheet, viewModel.hasCurrentListing, !viewModel.listingFailed,
                          viewModel.items.contains(where: { !$0.isParentEntry && $0.id == clicked }) else { return false }
                    viewModel.setCursor(clicked)
                    viewModel.setSelection(marks)
                }
                return true
            },
            onDoubleClick: { viewModel.enter() },
            onColumnCountChange: { viewModel.gridColumnCount = $0 },
            onDropFiles: { urls, sourceSide in appModel.copyDroppedFiles(urls, to: side, from: sourceSide) },
            onContextRename: { appModel.activate(side); appModel.perform(.rename) },
            onContextCopyName: { appModel.activate(side); appModel.perform(.copyName) },
            onContextCopyNameAndPath: { appModel.activate(side); appModel.perform(.copyNameAndPath) },
            onContextRevealInFolder: { appModel.activate(side); appModel.perform(.revealInFolder) },
            onContextDuplicate: { appModel.activate(side); appModel.perform(.duplicate) },
            onContextRevealInFinder: { appModel.activate(side); appModel.perform(.revealInFinder) },
            onContextGetInfo: { appModel.activate(side); appModel.perform(.getInfo) },
            onContextCut: { appModel.activate(side); appModel.handleKey(.clipboardCut) },
            onContextCopy: { appModel.activate(side); appModel.handleKey(.clipboardCopy) },
            onContextPaste: { appModel.activate(side); appModel.handleKey(.clipboardPaste) },
            onContextDelete: { appModel.activate(side); appModel.perform(.trash) },
            onContextPackArchive: { appModel.activate(side); appModel.perform(.packArchive) },
            onContextExtractArchive: { appModel.activate(side); appModel.perform(.extractArchive) },
            onContextTerminalHere: { appModel.activate(side); appModel.perform(.terminalHere) },
            devTools: appModel.installedDevTools,
            onContextOpenInTool: { appModel.activate(side); appModel.openInDevTool(id: $0) },
            useGroups: appModel.gridUseGroups,
            sortKey: viewModel.sortKey,
            onToggleGroups: { appModel.activate(side); appModel.toggleGridGroups() },
            onSort: { appModel.activate(side); viewModel.setSort($0) },
            onContextNewFolder: { appModel.activate(side); appModel.perform(.newFolder) },
            onContextNewFile: { appModel.activate(side); appModel.createFromTemplate($0) }
        )
    }

    private var panelStatus: some View {
        HStack(spacing: 6) {
            // Compact, non-interactive path so the inactive panel's directory
            // stays visible at a glance (the title-bar breadcrumb only shows
            // the active panel). Inside an archive: archive file + internal path;
            // on a server: user@host:/path.
            Text(ArchiveLocation.displayPath(for: viewModel.currentURL)
                 ?? (viewModel.isRemote ? RemoteLocation.displayLabel(for: viewModel.currentURL) : viewModel.currentURL.path))
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(Color.themeInfoText)

            Spacer(minLength: 10)

            objectCountText
            if viewModel.contentScanRemaining > 0 {
                Text("· Searching contents: \(viewModel.contentScanRemaining) left")
                    .foregroundStyle(Color.themeInfoText)
            } else if viewModel.contentSearchUnsupported {
                Text("· Text search: local folders only")
                    .foregroundStyle(Color.themeWarningText)
            }
            if !viewModel.selection.isEmpty {
                Text("· \(viewModel.selection.count) selected")
                if let summary = viewModel.selectionSizeSummary {
                    if summary.pending {
                        Text("· \(Self.bytes(summary.logical)) … (computing)")
                    } else if let allocated = summary.allocated {
                        Text("· \(Self.bytes(summary.logical)) (\(Self.bytes(allocated)) on disk)")
                    } else {
                        Text("· \(Self.bytes(summary.logical))")
                    }
                }
            }
            if viewModel.showHidden {
                Text("· incl. hidden")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.fileSize(count)
    }

    @ViewBuilder
    private var objectCountText: some View {
        if viewModel.isRecursiveSearchActive {
            if viewModel.isSearchingRecursively {
                if viewModel.searchProgress == nil {
                    Text("Searching this folder and subfolders …")
                }
            } else if viewModel.recursiveSearchStopped {
                Text("\(viewModel.visibleObjectCount) matches (stopped) · this folder & subfolders")
                    .foregroundStyle(.orange)
                    .help("Search stopped. The results are incomplete. Press Esc to clear the search.")
            } else if viewModel.searchResultsCapped {
                // The lister stops at its cap: say so instead of showing a round number.
                Text("\(viewModel.visibleObjectCount)+ matches (list limited) · this folder & subfolders")
                    .foregroundStyle(.orange)
                    .help("The search stops after \(DirectoryLister.maxSearchResults) hits — narrow the query to see everything.")
            } else {
                if let progress = viewModel.searchProgress, viewModel.errorMessage == nil {
                    SearchResultSummary(progress: progress, matches: viewModel.visibleObjectCount)
                } else {
                    Text("\(viewModel.visibleObjectCount) matches · this folder & subfolders")
                }
                if viewModel.searchSkippedErrors > 0 {
                    // Partial result: some folders could not be read.
                    Text("· \(viewModel.searchSkippedErrors) folders unreadable")
                        .foregroundStyle(.orange)
                        .help("Some folders could not be searched (permissions or I/O errors) — the result list is incomplete.")
                }
            }
        } else if viewModel.isSearching {
            Text("\(viewModel.visibleObjectCount) of \(viewModel.totalObjectCount) items")
        } else {
            Text("\(viewModel.visibleObjectCount) items")
        }
    }
}

/// Per-panel Places menu: quick locations, drives, network drives, cloud folders and SSH servers.
///
/// Picking an entry navigates this panel there; a server entry connects. The
/// list comes pre-cached from `SystemPlacesStore`, so opening the menu does no
/// blocking file-system work. ⌥F1/⌥F2 open it through `PlacesPopUpButton`.
private struct PlacesMenu: View {
    @ObservedObject var store: SystemPlacesStore
    let side: PanelSide
    let openToken: Int
    let onSelect: (URL) -> Void
    let onConnectServer: () -> Void
    let onEject: (URL) -> Void

    var body: some View {
        PlacesPopUpButton(
            groups: store.groups,
            openToken: openToken,
            onSelect: onSelect,
            onConnect: onConnectServer,
            onEject: onEject
        )
        .fixedSize()
        .help(side == .left ? "Places & Drives (⌥F1)" : "Places & Drives (⌥F2)")
    }
}

/// Native "Places ▾" pull-down (`NSPopUpButton`).
///
/// A SwiftUI `Menu` cannot be opened programmatically; this button can. A
/// click opens the menu, and a changed `openToken` (⌥F1/⌥F2) triggers
/// `performClick`. The native menu also brings arrow-key, Return and
/// type-select navigation.
struct PlacesPopUpButton: NSViewRepresentable {
    let groups: [PlaceGroup]
    let openToken: Int
    let onSelect: (URL) -> Void
    let onConnect: () -> Void
    let onEject: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .texturedRounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        context.coordinator.rebuild(button)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        context.coordinator.rebuild(button)
        // Open on a shortcut (⌥F1/⌥F2): only when the token changed and is
        // above its initial value 0.
        if context.coordinator.takeOpenRequest(openToken) {
            DispatchQueue.main.async { [weak button] in
                button?.performClick(nil)
            }
        }
    }

    /// Builds the menu and forwards the menu actions to the parent's closures.
    final class Coordinator: NSObject {
        var parent: PlacesPopUpButton
        private var lastToken: Int

        init(_ parent: PlacesPopUpButton) {
            self.parent = parent
            lastToken = parent.openToken
        }

        func takeOpenRequest(_ token: Int) -> Bool {
            guard lastToken != token else { return false }
            lastToken = token
            return token > 0
        }

        func rebuild(_ button: NSPopUpButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false

            // Pull-down: the first item is the visible button title.
            let titleItem = NSMenuItem(title: String(localized: "Places"), action: nil, keyEquivalent: "")
            menu.addItem(titleItem)

            for group in parent.groups {
                menu.addItem(.separator())
                let header = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)

                for entry in group.entries {
                    let item = NSMenuItem(
                        title: entry.name,
                        action: #selector(selectPlace(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = entry.url
                    item.image = NSImage(systemSymbolName: entry.icon, accessibilityDescription: nil)

                    if entry.canEject {
                        // Ejectable volume (network or external drive) → submenu with Open + Eject.
                        let submenu = NSMenu()
                        let open = NSMenuItem(title: String(localized: "Open"),
                                              action: #selector(selectPlace(_:)), keyEquivalent: "")
                        open.target = self
                        open.representedObject = entry.url
                        open.image = NSImage(systemSymbolName: "arrow.right.circle",
                                             accessibilityDescription: nil)
                        let eject = NSMenuItem(title: String(localized: "Eject"),
                                               action: #selector(ejectPlace(_:)), keyEquivalent: "")
                        eject.target = self
                        eject.representedObject = entry.url
                        eject.image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
                        submenu.addItem(open)
                        submenu.addItem(eject)
                        item.submenu = submenu
                        item.action = nil
                    }
                    menu.addItem(item)
                }
            }

            menu.addItem(.separator())
            let connect = NSMenuItem(title: String(localized: "Connect to Server / Network Drive …"),
                                     action: #selector(connectServer(_:)), keyEquivalent: "")
            connect.target = self
            connect.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: nil)
            menu.addItem(connect)

            button.menu = menu
        }

        @objc private func selectPlace(_ sender: NSMenuItem) {
            if let url = sender.representedObject as? URL { parent.onSelect(url) }
        }

        @objc private func ejectPlace(_ sender: NSMenuItem) {
            if let url = sender.representedObject as? URL { parent.onEject(url) }
        }

        @objc private func connectServer(_ sender: NSMenuItem) {
            parent.onConnect()
        }
    }
}

/// Native overflow pull-down of the tab bar (the chevron next to the "+").
///
/// It is an `NSPopUpButton`, not a SwiftUI `Menu`: a SwiftUI `Menu` shifts its
/// click area vertically, so only clicks below the symbol's center register.
/// The native control takes clicks on its whole area and brings arrow-key and
/// Return navigation in the menu.
private struct TabOverflowPopUpButton: NSViewRepresentable {
    let tabs: [FilePanelTab]
    let activeTabID: FilePanelTab.ID
    let onSelect: (FilePanelTab.ID) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.controlSize = .small
        // Our chevron image IS the arrow — turn off the built-in double arrow.
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        context.coordinator.rebuild(button)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        context.coordinator.rebuild(button)
    }

    /// Builds the tab menu and forwards a picked tab to `onSelect`.
    final class Coordinator: NSObject {
        var parent: TabOverflowPopUpButton

        init(_ parent: TabOverflowPopUpButton) { self.parent = parent }

        func rebuild(_ button: NSPopUpButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            // Pull-down: the first item is the visible button content.
            let titleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            titleItem.image = NSImage(systemSymbolName: "chevron.down",
                                      accessibilityDescription: String(localized: "Show All Tabs"))?
                .withSymbolConfiguration(config)
            menu.addItem(titleItem)

            for tab in parent.tabs {
                let item = NSMenuItem(title: tab.title,
                                      action: #selector(selectTab(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = tab.id
                item.state = tab.id == parent.activeTabID ? .on : .off
                menu.addItem(item)
            }
            button.menu = menu
        }

        @objc private func selectTab(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? FilePanelTab.ID else { return }
            parent.onSelect(id)
        }
    }
}

/// Collects the widths of the tab bar ("content" = all tabs together,
/// "visible" = visible scroll area) for overflow detection.
private struct TabBarWidthKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Free-space label for the volume of the current folder, next to the Places menu.
///
/// Full form: "667.46 / 994.61 GB free · 33 % used"; a narrow panel gets a
/// short form or nothing. The values are read off the main thread on every
/// folder change, because that is slow on network volumes. Hidden for remote
/// (sftp) folders.
private struct DiskSpaceIndicator: View {
    let url: URL
    @State private var capacity: Capacity?

    private struct Capacity: Equatable { let free: Int64; let total: Int64 }

    var body: some View {
        // Always-present HStack as the root (not a `Group` with only conditional
        // content) — otherwise `.task` doesn't fire reliably when there's no
        // content initially.
        HStack(spacing: 6) {
            if let cap = capacity, cap.total > 0 {
                // Text only, no bar, to save room in a narrow panel. Below
                // 10 % free space the label uses the warning color.
                let low = cap.free < cap.total / 10
                let used = VolumeCapacityReader.usedPercentString(free: cap.free, total: cap.total)
                // ViewThatFits picks the full form ("667.46 / 994.61 GB free ·
                // 33 % used"), the short form ("480 GB free") or nothing, so the
                // search toggles keep their room in a narrow panel. The tooltip
                // always has the full values.
                ViewThatFits(in: .horizontal) {
                    Text("\(Self.gbNumber(cap.free)) / \(Self.gbNumber(cap.total)) GB free · \(used) used")
                        .fixedSize()
                    Text("\(Self.gbWhole(cap.free)) GB free")
                        .fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                .font(.caption)
                .foregroundStyle(low ? Color.themeWarningText : Color.themeInfoText)
                .lineLimit(1)
                .help("\(Self.formatGB(cap.free)) of \(Self.formatGB(cap.total)) free · \(used) used")
            }
        }
        .task(id: url) { await load() }
    }

    private func load() async {
        guard !RemoteLocation.isRemote(url) else {
            await MainActor.run { capacity = nil }
            return
        }
        let target = url
        let result: Capacity? = await Task.detached(priority: .utility) {
            guard let read = VolumeCapacityReader.read(target) else { return nil }
            return Capacity(free: read.free, total: read.total)
        }.value
        // `.task(id:)` cancels the task on a folder change. Write the result on
        // the main actor, and only if the task was not cancelled.
        guard !Task.isCancelled else { return }
        await MainActor.run { capacity = result }
    }

    /// Decimal GB (1000-based, like macOS) without decimals, localized: "480".
    private static func gbWhole(_ bytes: Int64) -> String {
        (Double(bytes) / 1_000_000_000).formatted(.number.precision(.fractionLength(0)))
    }

    /// Decimal GB (1000-based, like macOS), 2 decimal places, localized.
    private static func formatGB(_ bytes: Int64) -> String {
        "\(gbNumber(bytes)) GB"
    }

    /// Plain number in decimal GB (no unit), 2 decimal places, localized.
    private static func gbNumber(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: gb)) ?? String(format: "%.2f", gb)
    }
}


/// Reads the free and total capacity of a volume.
enum VolumeCapacityReader {
    /// Free and total bytes of the volume containing `url`, or `nil` if the total is unknown.
    ///
    /// `volumeAvailableCapacityForImportantUsage` counts purgeable space, but it
    /// is only meaningful on APFS: on exFAT, FAT, NTFS and SMB it reports 0.
    /// There the plain available capacity (statfs) is used.
    static func read(_ url: URL) -> (free: Int64, total: Int64)? {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let plain = Int64(values.volumeAvailableCapacity ?? 0)
        let free = important > 0 ? important : plain
        return (free: free, total: Int64(total))
    }

    /// Localized share of used space, e.g. "92 %", clamped to 0…100; "–" without a total.
    static func usedPercentString(free: Int64, total: Int64) -> String {
        guard total > 0 else { return "–" }
        let used = max(0.0, min(1.0, 1.0 - Double(free) / Double(total)))
        let f = NumberFormatter()
        f.numberStyle = .percent
        f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: used)) ?? "\(Int((used * 100).rounded())) %"
    }
}
