import AppKit

enum ViewMode: String { case list, columns, icon, gallery }

final class PaneController: NSViewController, DirectoryModelDelegate, FileListDelegate, TabStripDelegate {

    var onURLChange: ((URL) -> Void)?
    var onBecomeActive: (() -> Void)?

    private var tabs: [TabState] = []
    private var activeTabIndex: Int = 0
    private var activeTab: TabState { tabs[activeTabIndex] }

    var currentURL: URL { activeTab.currentURL }

    let fileList: FileListController
    private let pathBar = PathBarView()
    private let toolbar = ToolbarView()
    private let statusBar = StatusBarView()
    private let tabStrip = TabStripView()
    private let hotbar = HotbarView()
    private let emptyState = EmptyStateView()
    let notesView = FolderNoteView()
    private var notesWidthConstraint: NSLayoutConstraint!
    private var notesVisible = false
    private let previewView = PreviewDrawerView()
    private var previewWidthConstraint: NSLayoutConstraint!
    private var previewVisible = false
    let terminalView = TerminalDrawerView()
    private var terminalHeightConstraint: NSLayoutConstraint!
    private var terminalVisible = false
    var isTerminalVisible: Bool { terminalVisible }
    var isNotesVisible: Bool { notesVisible }
    var isPreviewVisible: Bool { previewVisible }
    let gitDiffView = GitDiffDrawerView()
    private var gitDiffWidthConstraint: NSLayoutConstraint!
    private var gitDiffVisible = false
    var isGitDiffVisible: Bool { gitDiffVisible }

    private(set) var viewMode: ViewMode = .list
    private var isActive: Bool = false
    private var selection: SelectionModel { activeTab.selection }

    /// Free-space is queried via a kernel call (volumeAvailableCapacityForImportantUsageKey).
    /// Caching it for a few seconds keeps the status bar smooth during keyboard arrow
    /// navigation, which would otherwise fire that lookup on every selection change.
    private var cachedFreeBytesString: String = ""
    private var cachedFreeBytesAt: TimeInterval = 0
    private static let freeBytesTTL: TimeInterval = 5.0

    private var tabStripHeightConstraint: NSLayoutConstraint!
    private var hotbarHeightConstraint: NSLayoutConstraint!
    private var pathBarHeightConstraint: NSLayoutConstraint!
    private var statusBarHeightConstraint: NSLayoutConstraint!
    private var topPathBarConstraints: [NSLayoutConstraint] = []
    private var bottomPathBarConstraints: [NSLayoutConstraint] = []
    /// Inset for the first row of pane content. Non-zero when the window title
    /// bar is hidden, so the toolbar clears the traffic-light strip and lines up
    /// with the (also-inset) sidebar.
    private var topInsetConstraint: NSLayoutConstraint!
    /// Top inset applied when the window title bar is hidden (matches the
    /// sidebar inset in BrowserWindowController so both edges align).
    static let hiddenTitleBarInset: CGFloat = 28
    /// Fixed chrome-row heights (named so the constraint and any toggle that
    /// collapses/expands the row stay in lockstep).
    static let toolbarHeight: CGFloat = 36
    static let hotbarHeight: CGFloat = 32

    init(url: URL) {
        let initialTab = TabState(url: url)
        // Honor the user's "show hidden by default" preference for new panes.
        initialTab.model.showHidden = Settings.showHiddenByDefault
        self.tabs = [initialTab]
        self.fileList = FileListController(model: initialTab.model)
        super.init(nibName: nil, bundle: nil)
        initialTab.model.delegate = self
        self.fileList.delegate = self
    }

    func focusFilterFromVim() {
        toolbar.focusSearchField()
    }

    /// Briefly show a message in the status bar, then restore the normal
    /// item/selection summary. Used for transient feedback.
    func flashStatus(_ message: String) {
        statusBar.setSegments([.init(message, isMuted: false)])
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.updateStatus()
        }
    }

    /// Slide a drawer open/closed by animating its size constraint (the drawers
    /// pin their width/height to 0 when closed), instead of snapping. `onOpen`
    /// runs immediately with the drawer shown; `afterOpen` runs once the open
    /// slide finishes (e.g. to load content at full size); `afterClose` runs
    /// after the close slide, only if the drawer wasn't reopened meanwhile.
    private func animateDrawer(_ drawer: NSView, _ constraint: NSLayoutConstraint,
                               open: Bool, size: CGFloat,
                               onOpen: (() -> Void)? = nil,
                               afterOpen: (() -> Void)? = nil,
                               afterClose: (() -> Void)? = nil) {
        if open {
            drawer.isHidden = false
            onOpen?()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                constraint.constant = size
                self.view.layoutSubtreeIfNeeded()
            }, completionHandler: afterOpen)
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.allowsImplicitAnimation = true
                constraint.constant = 0
                self.view.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak drawer] in
                // Skip teardown if a quick re-open reset the constant.
                guard constraint.constant == 0 else { return }
                drawer?.isHidden = true
                afterClose?()
            })
        }
    }

    /// Toggle the bottom terminal drawer.
    func toggleTerminalDrawer() {
        terminalVisible.toggle()
        if terminalVisible {
            animateDrawer(terminalView, terminalHeightConstraint, open: true, size: 220,
                          onOpen: { [weak self] in self?.terminalView.cwd = self?.activeTab.currentURL ?? URL(fileURLWithPath: NSHomeDirectory()) })
            DispatchQueue.main.async { [weak self] in self?.terminalView.focusInput() }
        } else {
            animateDrawer(terminalView, terminalHeightConstraint, open: false, size: 220,
                          afterClose: { [weak self] in self?.terminalView.terminateRunning() })
        }
    }

    func toggleGitDiffDrawer() {
        gitDiffVisible.toggle()
        if gitDiffVisible {
            animateDrawer(gitDiffView, gitDiffWidthConstraint, open: true, size: 400, onOpen: { [weak self] in
                guard let self else { return }
                if let first = self.selectedURLs().first,
                   (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
                    self.gitDiffView.fileURL = first
                } else {
                    self.gitDiffView.fileURL = nil
                }
            })
        } else {
            animateDrawer(gitDiffView, gitDiffWidthConstraint, open: false, size: 400)
        }
    }

    func showGitDiffDrawer(for url: URL) {
        if !gitDiffVisible {
            gitDiffVisible = true
            animateDrawer(gitDiffView, gitDiffWidthConstraint, open: true, size: 400)
        }
        gitDiffView.fileURL = url
    }

    /// Toggle the right-side notes drawer.
    func toggleNotesDrawer() {
        notesVisible.toggle()
        if notesVisible {
            animateDrawer(notesView, notesWidthConstraint, open: true, size: 280,
                          onOpen: { [weak self] in self?.notesView.folderURL = self?.activeTab.currentURL })
        } else {
            notesView.saveNow()
            animateDrawer(notesView, notesWidthConstraint, open: false, size: 280)
        }
    }

    func togglePreviewDrawer() {
        previewVisible.toggle()
        if previewVisible {
            // Open to full width and lay out *before* loading, so QuickLook always
            // builds against a real, non-zero host frame. Loading from the slide's
            // completion handler was unreliable: AppKit fires that handler
            // synchronously — before the width constraint is committed — whenever the
            // change isn't animatable (e.g. the window isn't key), so the host read
            // 0pt-wide, PreviewDrawerView's size guard dropped the QLPreviewView, and
            // the pane stayed permanently blank. Snapping open (vs. the other drawers'
            // slide) is the deliberate trade for a preview that always renders.
            previewView.isHidden = false
            previewWidthConstraint.constant = LayoutMetrics.value(.previewPaneWidth)
            view.layoutSubtreeIfNeeded()
            updatePreviewContent()
        } else {
            animateDrawer(previewView, previewWidthConstraint,
                          open: false, size: LayoutMetrics.value(.previewPaneWidth))
        }
    }

    /// Update the preview drawer to the current selection (or the folder when
    /// nothing is selected). No-op while the drawer is closed.
    private func updatePreviewContent() {
        guard previewVisible else { return }
        previewView.url = selectedURLs().first ?? activeTab.currentURL
    }

    private func currentFreeBytesString() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedFreeBytesAt < PaneController.freeBytesTTL, !cachedFreeBytesString.isEmpty {
            return cachedFreeBytesString
        }
        let freeBytes = (try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ))?.volumeAvailableCapacityForImportantUsage ?? 0
        let s = SizeFormatter.string(Int64(freeBytes))
        cachedFreeBytesString = s
        cachedFreeBytesAt = now
        return s
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = PaneRootView()
        root.onMouseDown = { [weak self] in self?.becomeActive() }
        // Persist per-folder view memory when the user re-sorts via header/menu.
        fileList.onUserSortChange = { [weak self] in self?.saveFolderViewPref() }

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        pathBar.translatesAutoresizingMaskIntoConstraints = false
        hotbar.translatesAutoresizingMaskIntoConstraints = false
        fileList.view.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        tabStrip.delegate = self

        root.addSubview(toolbar)
        root.addSubview(tabStrip)
        root.addSubview(pathBar)
        root.addSubview(hotbar)
        root.addSubview(fileList.view)
        root.addSubview(emptyState)
        root.addSubview(gitDiffView)
        root.addSubview(previewView)
        root.addSubview(notesView)
        root.addSubview(terminalView)
        root.addSubview(statusBar)
        addChild(fileList)
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true
        notesView.isHidden = true
        notesWidthConstraint = notesView.widthAnchor.constraint(equalToConstant: 0)
        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewView.isHidden = true
        previewWidthConstraint = previewView.widthAnchor.constraint(equalToConstant: 0)
        gitDiffView.isHidden = true
        gitDiffWidthConstraint = gitDiffView.widthAnchor.constraint(equalToConstant: 0)
        gitDiffView.onClose = { [weak self] in self?.toggleGitDiffDrawer() }
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        terminalView.isHidden = true
        terminalHeightConstraint = terminalView.heightAnchor.constraint(equalToConstant: 0)

        tabStripHeightConstraint = tabStrip.heightAnchor.constraint(equalToConstant: 0)
        hotbarHeightConstraint = hotbar.heightAnchor.constraint(equalToConstant: PaneController.hotbarHeight)
        pathBarHeightConstraint = pathBar.heightAnchor.constraint(equalToConstant: 26)
        statusBarHeightConstraint = statusBar.heightAnchor.constraint(equalToConstant: 22)
        topInsetConstraint = toolbar.topAnchor.constraint(equalTo: root.topAnchor)
        topPathBarConstraints = [
            pathBar.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            hotbar.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
            terminalView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ]
        bottomPathBarConstraints = [
            hotbar.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            terminalView.bottomAnchor.constraint(equalTo: pathBar.topAnchor),
            pathBar.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ]

        NSLayoutConstraint.activate([
            topInsetConstraint,
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: PaneController.toolbarHeight),

            tabStrip.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabStripHeightConstraint,

            hotbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hotbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hotbarHeightConstraint,

            fileList.view.topAnchor.constraint(equalTo: hotbar.bottomAnchor),
            fileList.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            fileList.view.trailingAnchor.constraint(equalTo: gitDiffView.leadingAnchor),
            fileList.view.bottomAnchor.constraint(equalTo: terminalView.topAnchor),

            // Git Diff drawer sits between content and preview drawer
            gitDiffView.topAnchor.constraint(equalTo: hotbar.bottomAnchor),
            gitDiffView.trailingAnchor.constraint(equalTo: previewView.leadingAnchor),
            gitDiffView.bottomAnchor.constraint(equalTo: terminalView.topAnchor),
            gitDiffWidthConstraint,

            // Preview drawer sits between git diff drawer and notes drawer.
            previewView.topAnchor.constraint(equalTo: hotbar.bottomAnchor),
            previewView.trailingAnchor.constraint(equalTo: notesView.leadingAnchor),
            previewView.bottomAnchor.constraint(equalTo: terminalView.topAnchor),
            previewWidthConstraint,

            notesView.topAnchor.constraint(equalTo: hotbar.bottomAnchor),
            notesView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            notesView.bottomAnchor.constraint(equalTo: terminalView.topAnchor),
            notesWidthConstraint,

            terminalView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            terminalView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            terminalHeightConstraint,

            emptyState.topAnchor.constraint(equalTo: fileList.view.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: fileList.view.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: fileList.view.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: fileList.view.bottomAnchor),

            pathBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pathBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pathBarHeightConstraint,

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBarHeightConstraint,
        ])
        NSLayoutConstraint.activate(Settings.pathBarPosition == .top
                                    ? topPathBarConstraints : bottomPathBarConstraints)

        toolbar.onBack = { [weak self] in self?.goBack() }
        toolbar.onForward = { [weak self] in self?.goForward() }
        toolbar.onUp = { [weak self] in self?.goUp() }
        toolbar.onCommit = { [weak self] text in self?.commitTypedPath(text) }
        toolbar.onSearchChanged = { [weak self] q in self?.applyFilter(q) }
        toolbar.onSearchAccepted = { [weak self] in self?.focusFileList() }
        toolbar.onSearchCancelled = { [weak self] in self?.focusFileList() }

        pathBar.onSelectSegment = { [weak self] url in self?.navigate(to: url) }

        self.view = root
        subscribeToTheme(root)   // paints the chrome strip behind the inset toolbar
        updateAfterNavigate(announce: true, clearSelection: false)
        updateTabStripVisibility()
        applyHotbarVisibility()
        applyChromeVisibility()
        applyTopInset()
        // Honor the default-view preference now that the view hierarchy exists.
        if Settings.defaultView == .columns { setViewMode(.columns, persist: false) }
        DispatchQueue.main.async { [weak self] in
            self?.hotbar.target = self?.view.window?.windowController as? BrowserWindowController
        }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: Settings.didChange, object: nil)
    }

    @objc private func settingsChanged() {
        applyHotbarVisibility()
        applyChromeVisibility()
        applyTopInset()
        fileList.settingsDidChange()   // Calculate-Sizes / type-to-select / Use Groups
        updateTabStripVisibility()     // "Always show tab bar" toggle applies live
        updateStatus()                 // git-branch status segment updates live
    }

    /// Show or hide the customizable hotbar per the user setting. Hidden by
    /// default; collapses to zero height so the file list reclaims the space.
    private func applyHotbarVisibility() {
        hotbar.isHidden = !Settings.showHotbar
        hotbarHeightConstraint.constant = Settings.showHotbar ? PaneController.hotbarHeight : 0
    }

    /// Apply the path-control style and status-bar visibility, collapsing hidden
    /// bands to zero height.
    ///
    /// The path used to be drawn twice — an editable field in the toolbar AND a
    /// breadcrumb band beneath it. `Settings.pathControlStyle` now picks one, so
    /// the default chrome is a band shorter and shows the path once.
    private func applyChromeVisibility() {
        let style = Settings.pathControlStyle
        let showCrumbs = (style == .breadcrumb || style == .both)
        applyPathBarPosition()
        pathBar.isHidden = !showCrumbs
        pathBarHeightConstraint.constant = showCrumbs ? 26 : 0
        toolbar.setPathFieldVisible(style == .editableField || style == .both)
        statusBar.isHidden = !Settings.showStatusBar
        statusBarHeightConstraint.constant = Settings.showStatusBar ? 22 : 0
    }

    private func applyPathBarPosition() {
        NSLayoutConstraint.deactivate(topPathBarConstraints + bottomPathBarConstraints)
        NSLayoutConstraint.activate(Settings.pathBarPosition == .top
                                    ? topPathBarConstraints : bottomPathBarConstraints)
    }

    /// Pin the toolbar to the top of the pane. The window's traffic lights sit at
    /// the top-LEFT, over the sidebar — not over this main pane (which is to the
    /// sidebar's right) — so the toolbar never needs to clear them. Pushing it down
    /// when the title bar was hidden just left an empty band (a "blank row") at the
    /// top of the pane; the sidebar keeps its own inset to clear the lights.
    private func applyTopInset() {
        topInsetConstraint.constant = 0
    }

    func setActive(_ active: Bool, showBorder: Bool = false) {
        isActive = active
        // The accent border only marks WHICH pane is active — it's meaningless
        // (and reads as a stray blue outline) with a single pane, so only draw
        // it when the window is actually split.
        let border = active && showBorder
        view.wantsLayer = true
        view.layer?.borderColor = (border ? ThemeManager.shared.effectiveAccent.withAlphaComponent(0.45) : NSColor.clear).cgColor
        view.layer?.borderWidth = border ? 1 : 0
        // Focus the file list on activation — but don't yank focus away from the
        // sidebar (so keyboard users can drive the source list), and don't focus
        // the hidden list while in columns mode.
        if active, viewMode == .list, !(view.window?.firstResponder is NSOutlineView) {
            view.window?.makeFirstResponder(fileList.tableView)
        }
    }

    func becomeActive() {
        if !isActive { onBecomeActive?() }
    }

    // MARK: Navigation

    func navigate(to url: URL) {
        guard url != activeTab.currentURL else { return }
        activeTab.navigate(to: url)
        updateAfterNavigate(announce: true)
    }

    func goBack() {
        if !activeTab.goBack() { NSSound.beep(); return }
        updateAfterNavigate(announce: true)
    }

    func goForward() {
        if !activeTab.goForward() { NSSound.beep(); return }
        updateAfterNavigate(announce: true)
    }

    func goUp() {
        let parent = activeTab.currentURL.deletingLastPathComponent()
        guard parent.path != activeTab.currentURL.path else { NSSound.beep(); return }
        let childName = activeTab.currentURL.lastPathComponent
        navigate(to: parent)
        let tab = activeTab
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeTab === tab else { return }   // bail if the user switched tabs
            if let item = tab.model.items.first(where: { $0.name == childName }) {
                self.fileList.select(item: item, scroll: true)
            }
        }
    }

    // MARK: View-aware keyboard navigation (used by Vim mode)

    /// Move selection/focus by `delta` in whichever view is active.
    func vimMove(by delta: Int) {
        switch viewMode {
        case .icon:    iconVC?.moveSelection(by: delta)
        case .gallery: galleryVC?.moveFocus(by: delta)
        default:
            fileList.moveSelection(by: delta)
            syncSelectionFromList()
        }
    }
    func vimSelectFirst() {
        switch viewMode {
        case .icon:    iconVC?.selectFirst()
        case .gallery: galleryVC?.focusFirst()
        default:
            fileList.selectRow(0)
            syncSelectionFromList()
        }
    }
    func vimSelectLast() {
        switch viewMode {
        case .icon:    iconVC?.selectLast()
        case .gallery: galleryVC?.focusLast()
        default:
            fileList.selectRow(fileList.lastRowIndex)
            syncSelectionFromList()
        }
    }

    func openSelection() {
        // Icon/gallery keep their own selection; route those through the
        // alternate view so Enter / vim `l` open the focused item there too.
        if viewMode == .icon { iconVC?.openSelected(); return }
        if viewMode == .gallery { galleryVC?.openFocused(); return }
        let sel = fileList.selectedItems()
        if sel.isEmpty { NSSound.beep(); return }
        // Route through the same handler as double-click so folders enter,
        // archives open the browser, and files open in their default app.
        if let folder = sel.first(where: { $0.isDirectory }) {
            fileListOpenItem(folder)
        } else {
            for item in sel { fileListOpenItem(item) }
        }
    }

    func beginRenameSelection() {
        fileList.beginRenameSelection()
    }

    func commitInlineRename(to newName: String) {
        fileList.commitInlineRename(to: newName)
    }

    // MARK: Tabs

    func newTab(at url: URL?) {
        let target = url ?? activeTab.currentURL
        let newTab = TabState(url: target)
        newTab.model.delegate = self
        tabs.append(newTab)
        activeTabIndex = tabs.count - 1
        switchToActiveTabModel()
        updateAfterNavigate(announce: true)
        updateTabStripVisibility()
    }

    /// Snapshot for state-persistence.
    func sessionSnapshot() -> [String: Any] {
        let urls = tabs.map { $0.currentURL.path }
        return ["urls": urls, "active": activeTabIndex]
    }

    /// Replaces the pane's tabs from a snapshot (called during launch restore).
    /// The first tab is the one created in init; we navigate it to the first
    /// saved URL and append the rest.
    func restoreFromSnapshot(_ snap: [String: Any]) {
        guard let urls = snap["urls"] as? [String], !urls.isEmpty else { return }
        let fm = FileManager.default
        let valid = urls.filter { fm.fileExists(atPath: $0) }
        guard !valid.isEmpty else { return }
        // Replace ALL existing tabs — this is also called for workspace / git-branch
        // restore into an already-populated pane, where appending would accumulate
        // tabs and leak each dropped tab's model + FSEvents watcher.
        tabs[0].navigate(to: URL(fileURLWithPath: valid[0]))
        tabs[0].model.filterText = ""   // a restored workspace opens unfiltered; navigate's own
                                        // reset no-ops once the URL is already normalized (re-restore)
        if tabs.count > 1 { tabs.removeLast(tabs.count - 1) }   // drop tabs[1...]; their models/watchers dealloc
        activeTabIndex = 0
        for path in valid.dropFirst() {
            let t = TabState(url: URL(fileURLWithPath: path))
            t.model.delegate = self
            tabs.append(t)
        }
        let activeRaw = snap["active"] as? Int ?? 0
        activeTabIndex = max(0, min(activeRaw, tabs.count - 1))
        switchToActiveTabModel()
        updateAfterNavigate(announce: true)
        updateTabStripVisibility()
    }

    func closeActiveTab() {
        guard tabs.count > 1 else {
            view.window?.performClose(nil)
            return
        }
        tabs.remove(at: activeTabIndex)
        if activeTabIndex >= tabs.count { activeTabIndex = tabs.count - 1 }
        switchToActiveTabModel()
        updateAfterNavigate(announce: true, clearSelection: false)
        updateTabStripVisibility()
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index), index != activeTabIndex else { return }
        activeTabIndex = index
        switchToActiveTabModel()
        updateAfterNavigate(announce: true, clearSelection: false)
        updateTabStripVisibility()
    }

    /// Cycle to the next/previous tab (wraps around).
    func nextTab() { cycleTab(by: 1) }
    func prevTab() { cycleTab(by: -1) }
    private func cycleTab(by delta: Int) {
        guard tabs.count > 1 else { return }
        selectTab(at: (activeTabIndex + delta + tabs.count) % tabs.count)
    }

    /// Jump to the last tab (⌘9, browser convention).
    func selectLastTab() { selectTab(at: tabs.count - 1) }

    /// Move the active tab out into its own new window, then close it here.
    func moveActiveTabToNewWindow() {
        guard tabs.count > 1 else { return }
        let url = activeTab.currentURL
        (NSApp.delegate as? AppDelegate)?.openNewBrowserWindow(at: url)
        closeActiveTab()
    }

    /// Reorder the active tab left/right (no wrap); it stays active.
    func moveActiveTab(by delta: Int) {
        let dest = activeTabIndex + delta
        guard tabs.count > 1, tabs.indices.contains(dest) else { return }
        let t = tabs.remove(at: activeTabIndex)
        tabs.insert(t, at: dest)
        activeTabIndex = dest
        updateTabStripVisibility()
    }

    /// Put keyboard focus on this pane's file list (used by pane-switching).
    func focusFileList() {
        becomeActive()
        view.window?.makeFirstResponder(fileList.tableView)
    }

    func focusTerminal() {
        becomeActive()
        terminalView.focusInput()
    }

    func focusGitDiff() {
        becomeActive()
        gitDiffView.focus()
    }

    func focusNotes() {
        becomeActive()
        notesView.focus()
    }

    func compressSelection() { fileList.compressSelection() }
    func extractSelection() { fileList.extractSelection() }
    func makeAliasSelection() { fileList.makeAliasSelection() }
    func selectByPattern() { fileList.selectByPatternPrompt() }
    /// Test hook: select by glob without the prompt; returns the match count.
    func testSelectMatching(_ glob: String) -> Int { fileList.selectMatching(glob: glob) }
    func arrangeBy(_ key: SortKey) { fileList.setSortKey(key) }

    private func switchToActiveTabModel() {
        fileList.setModel(activeTab.model)
        fileList.restoreSelection(selection.urls)
    }

    private func updateTabStripVisibility() {
        let titles = tabs.map { $0.currentURL.lastPathComponent.isEmpty ? "/" : $0.currentURL.lastPathComponent }
        let tooltips = tabs.map { $0.currentURL.path }
        tabStrip.setTabs(titles, activeIndex: activeTabIndex, tooltips: tooltips)
        let multi = tabs.count > 1 || Settings.alwaysShowTabBar
        tabStrip.isHidden = !multi
        tabStripHeightConstraint.constant = multi ? 26 : 0
    }

    // TabStripDelegate
    func tabStripDidSelect(index: Int) { selectTab(at: index) }
    func tabStripDidRequestClose(index: Int) {
        guard tabs.indices.contains(index) else { return }
        if tabs.count == 1 { view.window?.performClose(nil); return }
        let wasActive = (index == activeTabIndex)
        tabs.remove(at: index)
        if activeTabIndex >= tabs.count { activeTabIndex = tabs.count - 1 }
        else if index < activeTabIndex { activeTabIndex -= 1 }
        if wasActive { switchToActiveTabModel() }
        updateAfterNavigate(announce: true, clearSelection: false)
        updateTabStripVisibility()
    }
    func tabStripDidRequestNew() { newTab(at: activeTab.currentURL) }

    // MARK: Pane ops

    func toggleHidden() {
        activeTab.model.showHidden.toggle()
    }

    /// `persist` records this as the folder's remembered view; pass false for
    /// non-user changes (applying the global default at launch, restore) so they
    /// don't masquerade as an explicit per-folder choice.
    func setViewMode(_ mode: ViewMode, persist: Bool = true) {
        guard mode != viewMode else { return }
        let keep = selection.urls   // preserve the selection across supported view switches
        viewMode = mode
        switch mode {
        case .columns: installColumnsView()
        case .icon:    installIconView()
        case .gallery: installGalleryView()
        case .list:    installListView()
        }
        // Re-apply the prior selection in the new view so switching views neither
        // loses the selection (icon/list) nor jumps to the first item (gallery).
        if !keep.isEmpty {
            switch mode {
            case .list:
                let set = Set(keep.map { $0.standardizedFileURL.path })
                if let it = activeTab.model.items.first(where: { set.contains($0.url.standardizedFileURL.path) }) {
                    fileList.select(item: it, scroll: true)
                }
            case .icon:    iconVC?.restoreSelection(keep)
            case .gallery: galleryVC?.restoreSelection(keep)
            case .columns:
                // Miller columns cannot faithfully restore an arbitrary root
                // selection without changing the visible column stack. Clear it
                // rather than allow an invisible selection to receive actions.
                selection.clear()
            }
        }
        if persist { saveFolderViewPref() }
    }

    // MARK: Per-folder view memory (Finder-style)

    private var applyingFolderPrefs = false

    /// Persist the current folder's view mode + sort so returning here restores
    /// it. No-op while applying a remembered pref, or if the feature is off.
    private func saveFolderViewPref() {
        guard !applyingFolderPrefs, Settings.rememberFolderViews else { return }
        FolderViewPrefs.set(activeTab.currentURL.path,
                            view: viewMode.rawValue,
                            sort: activeTab.model.sort)
    }

    /// Restore the remembered view mode + sort for the folder now shown (if any).
    /// The `!=` guards make this safe to call on every navigation: nothing
    /// happens unless the saved view actually differs from the current one.
    private func applyFolderPrefs() {
        guard Settings.rememberFolderViews else { return }
        applyingFolderPrefs = true
        defer { applyingFolderPrefs = false }
        if let p = FolderViewPrefs.get(activeTab.currentURL.path) {
            if let v = ViewMode(rawValue: p.view), v != viewMode { setViewMode(v) }
            fileList.applySort(p.sortDescriptor)
        } else {
            // Uncustomized folder → reset the VIEW to the global default so it
            // doesn't inherit the previous folder's view (Finder behavior). Sort
            // stays sticky across navigation.
            let defaultMode: ViewMode = (Settings.defaultView == .columns) ? .columns : .list
            if defaultMode != viewMode { setViewMode(defaultMode) }
        }
    }

    private var columnVC: ColumnViewController?
    private var iconVC: IconViewController?
    private var galleryVC: GalleryViewController?
    /// Remove any installed alternate (columns/icon/gallery) view controller.
    private func teardownAlternateViews() {
        columnVC?.view.removeFromSuperview(); columnVC?.removeFromParent(); columnVC = nil
        iconVC?.view.removeFromSuperview(); iconVC?.removeFromParent(); iconVC = nil
        galleryVC?.view.removeFromSuperview(); galleryVC?.removeFromParent(); galleryVC = nil
    }

    /// Pin an alternate view's edges into the content region (hotbar↓ to status,
    /// stopping at the notes drawer) — same frame the list view occupies.
    private func pinAlternate(_ v: NSView, in host: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: hotbar.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: previewView.leadingAnchor),
            v.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ])
    }

    private func installColumnsView() {
        guard let host = view as? PaneRootView else { return }
        teardownAlternateViews()
        // Hide the list rather than remove it — removing would deactivate the
        // empty-state and notes-drawer constraints that are pinned to it.
        fileList.view.isHidden = true
        emptyState.isHidden = true
        let col = ColumnViewController(pane: self)
        col.onSelectionChange = { [weak self] urls in
            self?.selection.replace(with: urls, focusedURL: urls.first)
            self?.updateStatus()
        }
        addChild(col)
        pinAlternate(col.view, in: host)
        columnVC = col
    }

    private func installIconView() {
        guard let host = view as? PaneRootView else { return }
        teardownAlternateViews()
        fileList.view.isHidden = true
        emptyState.isHidden = true
        let icon = IconViewController()
        addChild(icon)
        icon.onOpen = { [weak self] item in self?.fileListOpenItem(item) }
        icon.onSelectionChange = { [weak self] items in
            self?.selection.replace(with: items.map(\.url), focusedURL: items.first?.url)
            self?.updateStatus()
        }
        icon.onDrop = { [weak self] urls, folder, isCopy in
            guard let self else { return }
            let dest = folder?.url ?? self.currentURL
            if RemoteFileOps.routeTransfer(urls, into: dest, move: !isCopy,
                                           from: self.view.window) { self.reload() }
        }
        pinAlternate(icon.view, in: host)
        iconVC = icon
        icon.reload(activeTab.model.items, preserving: selection.urls)
    }

    private func installGalleryView() {
        guard let host = view as? PaneRootView else { return }
        teardownAlternateViews()
        fileList.view.isHidden = true
        emptyState.isHidden = true
        let gallery = GalleryViewController()
        addChild(gallery)
        gallery.onOpen = { [weak self] item in self?.fileListOpenItem(item) }
        gallery.onSelectionChange = { [weak self] items in
            self?.selection.replace(with: items.map(\.url), focusedURL: items.first?.url)
            self?.updateStatus()
        }
        pinAlternate(gallery.view, in: host)
        galleryVC = gallery
        gallery.reload(activeTab.model.items, preserving: selection.urls)
    }

    private func installListView() {
        teardownAlternateViews()
        fileList.view.isHidden = false
        // Re-evaluate the empty-state placeholder for the current contents.
        updateStatus()
    }

    func reload() {
        activeTab.model.reload()
    }

    func select(url: URL) {
        // Match by resolved path, falling back to the file name within the
        // current folder — a hit from search/go-to can carry a differently
        // normalized URL (/private/var…, Spotlight-resolved) than the model's
        // item, but it IS the item now listed here, so the name pins it.
        let target = url.resolvingSymlinksInPath().path
        let name = url.lastPathComponent
        if let item = activeTab.model.items.first(where: {
            $0.url.resolvingSymlinksInPath().path == target || $0.name == name
        }) {
            fileList.select(item: item, scroll: true)
        }
    }

    /// Create-and-reveal helpers (New Folder / New File): make the item, then
    /// select + inline-rename it once the asynchronous directory reload lands.
    func createNewFolder() {
        let created = SFTPLocation.isRemote(currentURL)
            ? RemoteFileOps.newFolder(in: currentURL)
            : FileOps.newFolder(in: currentURL)
        guard let url = created else { NSSound.beep(); return }
        fileList.queueReveal(url, rename: true); reload()
    }

    /// Test hook: create a folder and reveal it via a SYNCHRONOUS reload, so the
    /// resulting selection is deterministic (the async scan queue is saturated
    /// during the full test run). Exercises the same queueReveal + consume path.
    @discardableResult
    func testNewFolderSyncReveal() -> URL? {
        guard let url = FileOps.newFolder(in: currentURL) else { return nil }
        fileList.queueReveal(url, rename: false)
        activeTab.model.reload(sync: true)
        return url
    }
    func createNewFile() {
        guard let url = FileOps.newFile(in: currentURL) else { NSSound.beep(); return }
        fileList.queueReveal(url, rename: true); reload()
    }
    func createNewFolderWithSelection() {
        let sel = selectedURLs()
        guard !sel.isEmpty, let url = FileOps.newFolderWithItems(sel, in: currentURL) else { NSSound.beep(); return }
        fileList.queueReveal(url, rename: true); reload()
    }

    func selectedURLs() -> [URL] {
        selection.urls
    }

    /// Vim's visual-range extension changes NSTableView selection directly, so
    /// synchronise it immediately instead of waiting for AppKit's coalesced
    /// selection notification. File operations issued by the next keystroke
    /// then see the full visible range.
    func syncSelectionFromList() {
        let urls = fileList.selectedItems().map(\.url)
        selection.replace(with: urls, focusedURL: urls.first)
        updateStatus()
    }

    /// Copy currently selected files to the general pasteboard as file URLs.
    func copySelection() {
        // A copy keypress supersedes any pending cut — even with an empty
        // selection, so a stray ⌘C can't leave a cut live for the next paste
        // (which would then silently MOVE instead of copy).
        FileOps.clearCut()
        let urls = selectedURLs()
        guard !urls.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls.map { $0 as NSURL })
    }

    /// ⌘X — mark the selected files as cut: they render dimmed, and the next
    /// paste MOVES them into the destination instead of copying. A later copy
    /// (or another cut) cancels this one.
    func cutSelection() {
        let urls = selectedURLs()
        guard !urls.isEmpty else { NSSound.beep(); return }
        FileOps.markCut(urls, to: NSPasteboard.general)
    }

    /// Paste file URLs from the pasteboard into the current directory. If the
    /// pasteboard still holds an active cut, this moves; otherwise it copies.
    func pasteHere() {
        let pb = NSPasteboard.general
        let move = FileOps.consumeCutFlag(for: pb)
        if pasteRemote(from: pb, move: move) { return }
        FileOps.paste(pb, into: currentURL, move: move, from: view.window)
    }

    /// Paste file URLs from pasteboard into current directory (move semantics).
    func pasteMoveHere() {
        if pasteRemote(from: NSPasteboard.general, move: true) { return }
        FileOps.paste(NSPasteboard.general, into: currentURL, move: true, from: view.window)
    }

    /// Paste into a remote directory (upload). Returns true when it handled the
    /// paste, so the local path is skipped. FileOps.paste is FileManager-based
    /// and can't write to an sftp:// destination.
    private func pasteRemote(from pb: NSPasteboard, move: Bool) -> Bool {
        guard SFTPLocation.isRemote(currentURL) else { return false }
        let urls = (pb.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        guard !urls.isEmpty else { NSSound.beep(); return true }
        if RemoteFileOps.routeTransfer(urls, into: currentURL, move: move,
                                       from: view.window) { reload() }
        return true
    }

    /// Duplicate currently selected files in the current directory (Finder Cmd+D).
    func duplicateSelection() {
        let urls = selectedURLs()
        guard !urls.isEmpty else { NSSound.beep(); return }
        var lastCreated: URL?
        for u in urls {
            let dir = u.deletingLastPathComponent()
            let base = u.deletingPathExtension().lastPathComponent
            let ext = u.pathExtension
            var i = 1
            while true {
                let suffix = i == 1 ? " copy" : " copy \(i)"
                let candidate: URL
                if ext.isEmpty {
                    candidate = dir.appendingPathComponent(base + suffix)
                } else {
                    candidate = dir.appendingPathComponent(base + suffix).appendingPathExtension(ext)
                }
                if !FileManager.default.fileExists(atPath: candidate.path) {
                    do {
                        try FileManager.default.copyItem(at: u, to: candidate)
                        FileActionLog.shared.recordCreate(candidate, name: "Duplicate")
                        lastCreated = candidate
                    } catch {
                        NSSound.beep()
                    }
                    break
                }
                i += 1
                if i > 999 { NSSound.beep(); break }
            }
        }
        // Select the duplicate once it lands (Finder selects the copy). No rename
        // (Cmd+D leaves the name as-is), and reveal the last one for a multi-select.
        if let created = lastCreated { fileList.queueReveal(created, rename: false); reload() }
    }

    func showGoToFolderSheet() {
        guard let win = view.window else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Go to Folder"
        alert.informativeText = "Type a path. Use ~ for home."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "/path/to/folder"
        field.stringValue = activeTab.currentURL.path
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: win) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.commitTypedPath(field.stringValue)
        }
        DispatchQueue.main.async {
            field.window?.makeFirstResponder(field)
        }
    }

    func commitTypedPath(_ text: String) {
        var expanded = (text as NSString).expandingTildeInPath
        if expanded.isEmpty { return }
        if !expanded.hasPrefix("/") {
            expanded = (activeTab.currentURL.path as NSString).appendingPathComponent(expanded)
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
        if exists && isDir.boolValue {
            navigate(to: URL(fileURLWithPath: expanded))
        } else if exists {
            let url = URL(fileURLWithPath: expanded)
            navigate(to: url.deletingLastPathComponent())
            DispatchQueue.main.async { [weak self] in
                self?.select(url: url)
            }
        } else {
            NSSound.beep()
        }
    }

    private func applyFilter(_ text: String) {
        activeTab.model.filterText = text
    }

    private func updateAfterNavigate(announce: Bool, clearSelection: Bool = true) {
        if clearSelection || viewMode == .columns { selection.clear() }
        applyFolderPrefs()
        pathBar.url = activeTab.currentURL
        toolbar.canGoBack = activeTab.canGoBack
        toolbar.canGoForward = activeTab.canGoForward
        toolbar.pathText = activeTab.currentURL.path
        toolbar.syncFilterDisplay(activeTab.model.filterText)   // field follows the (nav-reset) filter
        if announce { onURLChange?(activeTab.currentURL) }
        if notesVisible { notesView.folderURL = activeTab.currentURL }
        if terminalVisible { terminalView.cwd = activeTab.currentURL }
        iconVC?.reload(activeTab.model.items, preserving: selection.urls)
        galleryVC?.reload(activeTab.model.items, preserving: selection.urls)
        // The column (Miller) view keeps its own column stack; reset it on
        // navigation after clearing the pane's canonical selection above.
        if columnVC != nil {
            columnVC?.reload()
        }
        updateStatus()
        updateTabStripVisibility()
    }

    private func updateGitDiffContent() {
        guard gitDiffVisible else { return }
        if let first = selectedURLs().first,
           (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            gitDiffView.fileURL = first
        } else {
            gitDiffView.fileURL = nil
        }
    }

    private func updateStatus() {
        updatePreviewContent()
        updateGitDiffContent()
        // Column View: the selection can sit in a deeper column than the folder the
        // model lists, so count that column's entries and read the selected items
        // from disk. (Counting the model showed e.g. "1 of 5 selected" for a file in
        // a 2-item subfolder, with no size, because the file is not in the model.)
        let columnView = viewMode == .columns ? columnVC : nil
        let total = columnView?.activeColumnEntryCount ?? activeTab.model.items.count
        let selected: [FileItem]
        if columnView != nil {
            // One stat per selected item; skip the size sum for huge selections.
            selected = selection.urls.count <= 500 ? selection.urls.compactMap { FileItem.load($0) } : []
        } else {
            selected = activeTab.model.items.filter { item in
                selection.urls.contains { $0.standardizedFileURL.resolvingSymlinksInPath().path == item.url.standardizedFileURL.resolvingSymlinksInPath().path }
            }
        }
        let selectedCount = selection.urls.count
        let freeStr = currentFreeBytesString()

        var segments: [StatusBarView.Segment] = []
        if selectedCount == 0 {
            segments.append(.init("\(total) item\(total == 1 ? "" : "s")"))
        } else {
            segments.append(.init("\(selectedCount) of \(total) selected"))
            let sumBytes = selected.reduce(Int64(0)) { $0 + max($1.size, 0) }
            if sumBytes > 0 {
                segments.append(.init(SizeFormatter.string(sumBytes), isMonospaced: true))
            }
            if selected.count == 1, let only = selected.first {
                segments.append(.init(only.url.deletingLastPathComponent().lastPathComponent + "/" + only.name,
                                      isMonospaced: true))
            }
        }
        if Settings.gitIntegrationEnabled, Settings.showGitBranchInStatusBar, let git = activeTab.model.gitRepoInfo {
            segments.append(.init("git: \(git.label)", isMonospaced: true, isMuted: false))
        }
        segments.append(.init("\(freeStr) free", isMuted: true))
        statusBar.setSegments(segments)

        // Empty state placeholder (list view only — the column view fills the
        // same region and manages its own emptiness).
        let filterIsActive = !activeTab.model.filterText.isEmpty
        if total == 0 && viewMode == .list {
            if filterIsActive {
                emptyState.configureNoMatches(query: activeTab.model.filterText)
            } else {
                emptyState.configureEmpty()
            }
            setEmptyStateVisible(true)
        } else {
            setEmptyStateVisible(false)
        }
    }

    /// Fade the empty-state card in/out, but only on an actual visibility change
    /// — updateStatus() runs on every recompute and selection change, so we must
    /// not re-animate while it's already in its target state.
    private func setEmptyStateVisible(_ visible: Bool) {
        let currentlyVisible = !emptyState.isHidden && emptyState.alphaValue > 0
        guard visible != currentlyVisible else { return }
        if visible {
            emptyState.alphaValue = 0
            emptyState.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                self.emptyState.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                self.emptyState.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                if self?.emptyState.alphaValue == 0 { self?.emptyState.isHidden = true }
            })
        }
    }

    // MARK: DirectoryModelDelegate

    func directoryModelDidUpdate(_ model: DirectoryModel) {
        // Only update UI if the changed model belongs to the active tab.
        if model === activeTab.model {
            selection.retain(available: activeTab.model.items)
            fileList.reload()
            iconVC?.reload(activeTab.model.items, preserving: selection.urls)
            galleryVC?.reload(activeTab.model.items, preserving: selection.urls)
            updateStatus()
        }
    }

    func directoryModelDidUpdateGitStatus(_ model: DirectoryModel) {
        // Items are unchanged — repaint badges in place, no full reload.
        if model === activeTab.model {
            fileList.refreshGitBadges()
            updateStatus()   // refresh the "git: <branch>" status segment (incl. clearing it)
        }
    }

    // MARK: FileListDelegate

    func fileListSelectionChanged() {
        syncSelectionFromList()
    }
    func fileListOpenItem(_ item: FileItem) {
        if SFTPLocation.isRemote(item.url) {
            // Remote: folders navigate in place; files download a copy and open
            // it locally (read-only — we don't sync edits back to the server).
            if item.isDirectory {
                if Settings.doubleClickFolderOpensNewTab { newTab(at: item.url) }
                else { navigate(to: item.url) }
            } else {
                downloadAndOpenRemote(item)
            }
            return
        }
        if item.isPackage {
            NSWorkspace.shared.open(item.url)   // launch the app/bundle
        } else if item.isDirectory {
            if Settings.doubleClickFolderOpensNewTab {
                newTab(at: item.url)
            } else {
                navigate(to: item.url)
            }
        } else if Archive.isArchive(item.url) {
            if let wc = view.window?.windowController as? BrowserWindowController {
                ArchiveSheetController.show(for: wc, archive: item.url)
            }
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    /// Download a remote (SFTP) file to a temp copy and open it with the default
    /// app. Runs off-main; beeps on failure.
    private func downloadAndOpenRemote(_ item: FileItem) {
        guard let (conn, path) = SFTPLocation.parse(item.url) else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rascal-sftp", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let local = dir.appendingPathComponent(item.name)
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = SFTPClient.download(conn, remotePath: path, to: local)
            DispatchQueue.main.async {
                if ok { NSWorkspace.shared.open(local) } else { NSSound.beep() }
            }
        }
    }
    func fileListEnterParent() { goUp() }
    /// Browse inside a bundle (Show Package Contents) — navigate in, treating
    /// the package as an ordinary folder.
    func fileListShowPackageContents(_ url: URL) { navigate(to: url) }
    func fileListShowGitDiff(for url: URL) {
        showGitDiffDrawer(for: url)
    }
    func fileListBecameActive() { becomeActive() }
    func fileListRequestAddPane() {
        becomeActive()
        (view.window?.windowController as? BrowserWindowController)?.addPane(nil)
    }
    func fileListBeginTypeAhead(initial: String) {
        toolbar.focusSearchField(insert: initial)
    }

    func clearFilter() {
        toolbar.clearSearchField()
        view.window?.makeFirstResponder(fileList.tableView)
    }

    // MARK: Test accessors

    var testCurrentItems: [FileItem] { activeTab.model.items }
    var testTabCount: Int { tabs.count }
    var testActiveTabIndex: Int { activeTabIndex }
    var testModel: DirectoryModel { activeTab.model }
    func testSetFilter(_ s: String) { activeTab.model.filterText = s }
    func testSetSort(_ s: SortDescriptor) { activeTab.model.sort = s }
    func testSelectItem(_ item: FileItem) {
        fileList.select(item: item, scroll: false)
    }
    func testReloadSync() {
        activeTab.model.reload(sync: true)
    }
    var testFileList: FileListController { fileList }
    var testColumnVC: ColumnViewController? { columnVC }
    var testToolbarVisible: Bool { !toolbar.isHidden }
    var testHotbarVisible: Bool { !hotbar.isHidden }
    var testTabStripVisible: Bool { !tabStrip.isHidden }
    var testTabStrip: TabStripView { tabStrip }
    var testPreviewVisible: Bool { previewVisible }
    var testPreviewHostSize: NSSize { previewView.testQLHostSize }
    var testPreviewHasQLView: Bool { previewView.testHasLiveQLView }
    var testHotbarHeight: CGFloat { hotbarHeightConstraint.constant }
    var testToolbarTopInset: CGFloat { topInsetConstraint.constant }
    var testPathBarPosition: Settings.PathBarPosition {
        topPathBarConstraints.allSatisfy(\.isActive) ? .top : .bottom
    }
    func testToolbarHasFocusAPI() -> Bool {
        // Compile-time presence — calling shouldn't crash.
        toolbar.focusSearchField()
        return true
    }
    func testFocusSearchField(insert: String? = nil) {
        toolbar.focusSearchField(insert: insert)
    }
    func testCancelSearch() -> Bool {
        return toolbar.testSimulateCancelSearch()
    }
    func testAcceptSearch() -> Bool {
        return toolbar.testSimulateAcceptSearch()
    }
}

/// Root view that reports mouse-down so we can mark a pane active on click.
private final class PaneRootView: NSView, ThemeObserving {
    var onMouseDown: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc func applyTheme() {
        wantsLayer = true
        // Match the toolbar so the inset strip above it (title-bar-hidden mode)
        // reads as one continuous top bar rather than a mismatched gap.
        layer?.backgroundColor = ThemeManager.shared.current.toolbarBackground.cgColor
    }
    deinit { NotificationCenter.default.removeObserver(self) }
}
