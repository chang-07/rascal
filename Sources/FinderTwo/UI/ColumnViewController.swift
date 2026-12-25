import AppKit

/// NSBrowser reports a content-driven intrinsic size (≈ visible columns × column
/// width), so pushing/popping columns changed the view's fitting size — a second
/// path (besides the split controller's preferredContentSize) that could nudge
/// the window. Returning noIntrinsicMetric decouples column count from layout
/// size; the browser fills its host via edge constraints and scrolls instead.
private final class FixedWidthBrowser: NSBrowser {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
    /// NSBrowser.tile() grows the browser's OWN frame to fit every column, which —
    /// through the window's constraint-based layout — widened the whole window as
    /// columns were pushed (confirmed in the trace as
    /// -[NSWindow _changeWindowFrameFromConstraintsIfNecessary]). Clamp the width to
    /// the host so NSBrowser keeps its frame fixed and uses its horizontal scroller
    /// instead of widening itself (and the window).
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let cap = superview?.bounds.width, cap > 0 {
            size.width = min(size.width, cap)
        }
        super.setFrameSize(size)
    }
}

/// Browser cell whose selection band follows the active theme (the List view's
/// rows use `selectionBackground`; a bare NSBrowserCell always used the system
/// accent). The System theme keeps AppKit's default highlight.
private final class ThemedBrowserCell: NSBrowserCell {
    override func highlightColor(in controlView: NSView) -> NSColor? {
        let t = ThemeManager.shared.current
        return t.id == "system" ? super.highlightColor(in: controlView) : t.selectionBackground
    }
}

/// NSBrowser-based Miller column view. The browser owns the per-column data
/// (each column is the contents of one path component); we drive its delegate
/// from the active tab's DirectoryModel for the root and use direct filesystem
/// calls for deeper columns.
final class ColumnViewController: NSViewController, NSBrowserDelegate, ThemeObserving {

    weak var pane: PaneController?
    private let browser = FixedWidthBrowser()
    /// The directory column 0 shows. Deeper columns are NOT tracked in a parallel
    /// array: NSBrowser loads column N+1 by itself when a folder is clicked, and it
    /// asks `numberOfRowsInColumn:` before our action handler runs. A separate
    /// `columnURLs` array was one step behind at that moment, so the new column
    /// got the row count of a different folder — the extra rows drew as empty
    /// "phantom" folders with disclosure arrows. `directory(forColumn:)` derives
    /// every column from the browser's own selection instead, so the row count
    /// and the cell contents always describe the same folder.
    private var rootURL: URL?

    init(pane: PaneController) {
        self.pane = pane
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        browser.translatesAutoresizingMaskIntoConstraints = true   // autoresizing, not constraints (see host setup)
        browser.delegate = self
        browser.hasHorizontalScroller = true
        browser.minColumnWidth = 180
        // Fixed-width columns, no user/auto column resizing. .userColumnResizing
        // makes NSBrowser manage column widths dynamically, which imposes a
        // content-driven width demand that pushed the window/panes around as you
        // drilled. .noColumnResizing pins every column to defaultColumnWidth so the
        // browser's width is constant; overflow scrolls horizontally.
        browser.columnResizingType = .noColumnResizing
        browser.setDefaultColumnWidth(220)
        browser.allowsMultipleSelection = true
        browser.allowsEmptySelection = true
        browser.target = self
        browser.action = #selector(handleSelection)
        browser.doubleAction = #selector(handleDoubleClick)
        browser.takesTitleFromPreviousColumn = true
        // No maxVisibleColumns target — NSBrowser uses the available width and the
        // horizontal scroller, never asking to grow to show a fixed column count.
        // Host the browser with autoresizing springs, NOT AutoLayout constraints.
        // NSBrowser's columns impose a *required* minimum width; pinned to the host
        // with required edge constraints, that demand propagated up and made AppKit
        // grow the whole window to fit as columns were pushed — confirmed in the
        // trace as -[NSWindow _changeWindowFrameFromConstraintsIfNecessary]. Springs
        // keep the demand contained: the browser just fills the host (kept in sync in
        // viewDidLayout) and scrolls columns horizontally instead of widening the
        // window.
        let host = NSView()
        browser.autoresizingMask = [.width, .height]
        host.addSubview(browser)
        self.view = host

        applyTheme()
        subscribeToTheme(self)
        reload()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        browser.frame = view.bounds   // fill the host without participating in its constraints
    }

    @objc func applyTheme() {
        let t = ThemeManager.shared.current
        if t.id == "system" {
            browser.backgroundColor = .controlBackgroundColor
        } else {
            browser.backgroundColor = t.background
        }
        // Fit the row to the theme font: the browser sizes its rows from the cell
        // prototype, so a prototype with the 13pt default font clipped the
        // descenders of larger or monospaced theme fonts. (NSBrowser.rowHeight is
        // not an option: it raises unless the item-based delegate API is used.)
        let proto = ThemedBrowserCell()
        proto.font = ThemeManager.shared.font()
        browser.cellPrototype = proto
        // NSBrowser configures a cell once, when the cell is loaded, and does not
        // repaint columns it already made with a new background. Rebuild the
        // columns along the current path so the new font, text color, selection
        // color and background reach every column, not only the ones made after
        // the theme change.
        guard rootURL != nil else { return }
        let path = browser.path()
        browser.loadColumnZero()
        if path.count > 1 { browser.setPath(path) }
        browser.needsDisplay = true
    }

    func reload() {
        guard let pane = pane else { return }
        entryCache.removeAll()
        rootURL = pane.currentURL
        browser.loadColumnZero()
    }

    /// The folder whose contents `column` shows: the root for column 0, else the
    /// folder selected in the column to its left. nil when that column has no
    /// single selected folder (then NSBrowser should not show the column at all).
    private func directory(forColumn column: Int) -> URL? {
        guard let root = rootURL, column >= 0 else { return nil }
        if column == 0 { return root }
        guard let parent = directory(forColumn: column - 1) else { return nil }
        let row = browser.selectedRow(inColumn: column - 1)
        let kids = entries(in: parent)
        guard row >= 0, kids.indices.contains(row), kids[row].isDir else { return nil }
        return kids[row].url
    }

    private struct ColEntry { let url: URL; let isDir: Bool; let isHidden: Bool }
    /// Per-directory listing cache. NSBrowser calls `entries(in:)` once per
    /// visible cell *and* per row count, so without this the whole directory is
    /// re-read and re-stat-ed on every redraw — and resolving `isDir` once per
    /// entry (not twice per sort comparison) removes an O(n log n) stat storm.
    private var entryCache: [URL: [ColEntry]] = [:]

    private func entries(in url: URL) -> [ColEntry] {
        if let cached = entryCache[url] { return cached }
        // FastDirScan returns name + isDirectory from one lstat per entry —
        // far cheaper than contentsOfDirectory + a resourceValues call per URL.
        let showHidden = pane?.testModel.showHidden ?? false
        let resolved: [ColEntry] = FastDirScan.list(url).compactMap { e in
            if !showHidden && e.isHidden { return nil }
            return ColEntry(url: e.url, isDir: e.isDirectory, isHidden: e.isHidden)
        }
        let sorted = resolved.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
        entryCache[url] = sorted
        return sorted
    }

    // MARK: NSBrowserDelegate

    func browser(_ sender: NSBrowser, numberOfRowsInColumn column: Int) -> Int {
        guard let url = directory(forColumn: column) else { return 0 }
        return entries(in: url).count
    }

    func browser(_ sender: NSBrowser, willDisplayCell cell: Any, atRow row: Int, column: Int) {
        guard let cell = cell as? NSBrowserCell, let url = directory(forColumn: column) else { return }
        let kids = entries(in: url)
        guard kids.indices.contains(row) else { return }
        let kid = kids[row]
        cell.isLeaf = !kid.isDir
        // Same font and label colors as the List view's name cell: the theme's
        // (possibly monospaced) font at the user's size, and the theme palette for
        // custom themes. The System theme keeps semantic colors for light/dark.
        let t = ThemeManager.shared.current
        let font = ThemeManager.shared.font()
        cell.font = font
        let name = kid.url.lastPathComponent
        // One line, truncated in the middle like Finder. Without this a long name
        // wraps at the space and the row shows only its first word.
        cell.wraps = false
        cell.lineBreakMode = .byTruncatingMiddle
        if t.id == "system" {
            cell.title = name
        } else {
            cell.attributedStringValue = NSAttributedString(string: name, attributes: [
                .font: font,
                .foregroundColor: kid.isHidden ? t.labelTertiary : t.labelPrimary,
                .paragraphStyle: Self.titleStyle,
            ])
        }
        // NSBrowserCell draws its image at the image's own size. IconCache icons
        // are shared NSImage instances, so never trust (or change) their size:
        // draw a 16pt copy if anything left one at another size.
        let icon = IconCache.shared.icon(forURL: kid.url, isDirectory: kid.isDir)
        if icon.size == Self.iconSize {
            cell.image = icon
        } else {
            let small = icon.copy() as! NSImage
            small.size = Self.iconSize
            cell.image = small
        }
    }
    private static let iconSize = NSSize(width: 16, height: 16)
    private static let titleStyle: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingMiddle
        return p
    }()

    /// Verify hook: drill into the first subfolder of the deepest column (push a column).
    @discardableResult
    func testDrillIntoFirstFolder() -> Bool {
        let col = max(0, browser.lastColumn)
        guard let dir = directory(forColumn: col) else { return false }
        let kids = entries(in: dir)
        guard let row = kids.firstIndex(where: { $0.isDir }) else { return false }
        browser.selectRow(row, inColumn: col)
        handleSelection()
        return true
    }
    var testColumnCount: Int { browser.lastColumn + 1 }
    var testBrowserWidth: CGFloat { browser.frame.width }
    /// Test hook: what the browser itself reports for `column` (row count, and
    /// the titles of rows the delegate filled in).
    func testColumnRows(_ column: Int) -> (count: Int, titles: [String]) {
        let n = browser(browser, numberOfRowsInColumn: column)
        let titles: [String] = (0..<n).map { row in
            let cell = ThemedBrowserCell()
            browser(browser, willDisplayCell: cell, atRow: row, column: column)
            return cell.stringValue
        }
        return (n, titles)
    }

    /// Test hook: select a row the way a mouse click does BEFORE the action is
    /// sent (NSBrowser selects, then loads column N+1, then calls the action).
    /// Returns false when the selection did not register (headless NSBrowser).
    @discardableResult
    func testSelectRowWithoutAction(_ row: Int, inColumn column: Int) -> Bool {
        browser.selectRow(row, inColumn: column)
        return browser.selectedRow(inColumn: column) == row
    }
    func testSendSelectionAction() { handleSelection() }
    func testRowIndex(named name: String, inColumn column: Int) -> Int? {
        guard let dir = directory(forColumn: column) else { return nil }
        return entries(in: dir).firstIndex { $0.url.lastPathComponent == name }
    }

    /// Number of entries in the column that holds the selection (or column 0 when
    /// nothing is selected) — what the status bar's "N items" / "x of N" counts.
    /// The pane's model only knows the root folder, so in Column View it showed
    /// the root's count while the selection sat in a deeper column.
    var activeColumnEntryCount: Int {
        let col = max(0, browser.selectedColumn)
        guard let dir = directory(forColumn: col) else { return 0 }
        return entries(in: dir).count
    }

    /// Reports the URLs selected in the active (deepest selected) column so the
    /// pane can run file commands (cut/copy/Get Info/…) on the real selection.
    var onSelectionChange: (([URL]) -> Void)?

    /// URLs currently highlighted in the active column (supports multi-select).
    func selectedURLs() -> [URL] {
        let col = browser.selectedColumn
        guard col >= 0, let dir = directory(forColumn: col) else { return [] }
        let kids = entries(in: dir)
        return (browser.selectedRowIndexes(inColumn: col) ?? IndexSet()).compactMap {
            kids.indices.contains($0) ? kids[$0].url : nil
        }
    }

    @objc private func handleSelection() {
        // When a row in column N is selected, push column N+1 if it's a folder.
        let col = browser.selectedColumn
        guard col >= 0, let dir = directory(forColumn: col) else { onSelectionChange?([]); return }
        let kids = entries(in: dir)
        let rows = browser.selectedRowIndexes(inColumn: col) ?? IndexSet()
        let selUrls = rows.compactMap { kids.indices.contains($0) ? kids[$0].url : nil }
        // A single selected folder shows its contents in column N+1; anything else
        // (a file, several rows) ends the browser at column N. Mouse clicks already
        // get this from NSBrowser; programmatic selection (vim keys, test hooks)
        // does not, so make it true either way. Never add a column on top of one
        // NSBrowser already loaded.
        let row = browser.selectedRow(inColumn: col)
        if rows.count == 1, kids.indices.contains(row), kids[row].isDir {
            if browser.lastColumn == col {
                browser.addColumn()
            } else {
                // Column N+1 exists: reload it (it may still show an earlier
                // selection) and make it the last one.
                browser.reloadColumn(col + 1)
            }
            browser.scrollColumnToVisible(col + 1)
        } else if browser.lastColumn > col {
            browser.lastColumn = col
        }
        onSelectionChange?(selUrls)
    }

    /// Test hook: select row 0 of column 0 and return the resulting selection.
    @discardableResult
    func testSelectFirstRow() -> [URL] {
        guard browser(browser, numberOfRowsInColumn: 0) > 0 else { return [] }
        browser.selectRow(0, inColumn: 0)
        handleSelection()
        return selectedURLs()
    }

    @objc private func handleDoubleClick() {
        let col = browser.selectedColumn
        guard col >= 0, let dir = directory(forColumn: col) else { return }
        let row = browser.selectedRow(inColumn: col)
        guard row >= 0 else { return }
        let kids = entries(in: dir)
        guard kids.indices.contains(row) else { return }
        let sel = kids[row]
        if sel.isDir {
            pane?.navigate(to: sel.url)
        } else {
            NSWorkspace.shared.open(sel.url)
        }
    }
}
