import AppKit
import QuickLookUI

/// Gallery view: a large Quick Look preview of the focused item above a
/// horizontal filmstrip of thumbnails. Click a thumb to preview it,
/// double-click (or Return) to open.
final class GalleryViewController: NSViewController, ThemeObserving {
    var onOpen: ((FileItem) -> Void)?
    var onSelectionChange: (([FileItem]) -> Void)?

    private let qlHost = NSView()
    private var ql: QLPreviewView?
    private let nameLabel = NSTextField(labelWithString: "")
    private let strip = NSStackView()
    private var items: [FileItem] = []
    private(set) var focused: FileItem?
    private var stripButtons: [NSButton] = []
    /// How many items the cap dropped from the current folder — drives the
    /// "+N more" indicator so a large folder doesn't look like it's hiding files.
    private var truncatedCount = 0

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        qlHost.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)

        strip.orientation = .horizontal
        strip.spacing = 8
        strip.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        strip.translatesAutoresizingMaskIntoConstraints = false
        let stripScroll = NSScrollView()
        stripScroll.hasHorizontalScroller = true
        stripScroll.hasVerticalScroller = false
        stripScroll.drawsBackground = false
        stripScroll.documentView = strip
        stripScroll.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(qlHost)
        root.addSubview(nameLabel)
        root.addSubview(stripScroll)
        NSLayoutConstraint.activate([
            qlHost.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            qlHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            qlHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            nameLabel.topAnchor.constraint(equalTo: qlHost.bottomAnchor, constant: 6),
            nameLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            nameLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            stripScroll.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 6),
            stripScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stripScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stripScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stripScroll.heightAnchor.constraint(equalToConstant: 92),
            strip.heightAnchor.constraint(equalTo: stripScroll.heightAnchor),
        ])
        view = root
        subscribeToTheme(self)
    }

    @objc func applyTheme() {
        let t = ThemeManager.shared.current
        let bg: NSColor = t.id == "system" ? .controlBackgroundColor : t.background
        view.layer?.backgroundColor = bg.cgColor
        nameLabel.textColor = t.id == "system" ? .labelColor : t.labelPrimary
    }

    /// The filmstrip builds one control per item, so cap it — a 50k-file folder
    /// would otherwise instantiate 50k live buttons in a single layout pass and
    /// hang. Gallery is for browsing media; the first few hundred is plenty.
    private static let maxStripItems = 400

    func reload(_ items: [FileItem], preserving preferredSelection: [URL]? = nil) {
        let selectedPaths = Set((preferredSelection ?? focused.map { [$0.url] } ?? [])
            .map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
        truncatedCount = max(0, items.count - Self.maxStripItems)
        self.items = items.count > Self.maxStripItems ? Array(items.prefix(Self.maxStripItems)) : items
        rebuildStrip()
        if let item = self.items.first(where: {
            selectedPaths.contains($0.url.standardizedFileURL.resolvingSymlinksInPath().path)
        }) {
            focus(item)
        } else {
            focus(selectedPaths.isEmpty ? self.items.first : nil)
        }
    }

    private func rebuildStrip() {
        strip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stripButtons.removeAll()
        for (i, item) in items.enumerated() {
            let b = NSButton(title: "", target: self, action: #selector(thumbClicked(_:)))
            b.tag = i
            b.imagePosition = .imageOnly
            b.bezelStyle = .smallSquare
            b.isBordered = true
            // IconCache hands out SHARED NSImage instances (one per extension, one
            // folder icon). Resizing the shared one in place made every other view
            // that draws it at its natural size — the column view's NSBrowserCell —
            // show 56pt icons after Gallery had been opened once. Resize a copy.
            let icon = IconCache.shared.icon(for: item).copy() as! NSImage
            icon.size = NSSize(width: 56, height: 56)
            b.image = icon
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 72).isActive = true
            b.toolTip = item.name
            b.setAccessibilityLabel(item.name)   // toolTip alone isn't an AX label
            let dbl = NSClickGestureRecognizer(target: self, action: #selector(thumbDoubleClicked(_:)))
            dbl.numberOfClicksRequired = 2
            b.addGestureRecognizer(dbl)
            strip.addArrangedSubview(b)
            stripButtons.append(b)
        }
        // The strip is capped for performance (see maxStripItems). Surface the
        // remainder so a big folder doesn't look like it's silently dropping files —
        // the full set is always in List/Column view and the status-bar count.
        if truncatedCount > 0 {
            let more = NSTextField(labelWithString: "+\(truncatedCount) more")
            more.font = .systemFont(ofSize: 11)
            more.textColor = .secondaryLabelColor
            more.alignment = .center
            more.translatesAutoresizingMaskIntoConstraints = false
            more.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            more.toolTip = "Gallery shows the first \(Self.maxStripItems) items for performance. Switch to List or Column view to see all \(items.count + truncatedCount)."
            strip.addArrangedSubview(more)
        }
    }

    private func focus(_ item: FileItem?) {
        focused = item
        loadPreview(item?.url)
        nameLabel.stringValue = item?.name ?? "No selection"
        for (i, b) in stripButtons.enumerated() {
            b.keyEquivalent = ""
            b.layer?.borderWidth = 0
            b.state = (items.indices.contains(i) && items[i] == item) ? .on : .off
        }
        onSelectionChange?(item.map { [$0] } ?? [])
    }

    /// Recreate the QLPreviewView for each item rather than reusing one: swapping
    /// `previewItem` on a live QLPreviewView trips its overlay scroller / KVO and
    /// crashes on scrollable content like PDFs (see PreviewDrawerView). Load only
    /// once the host has a real, non-zero frame.
    private func loadPreview(_ url: URL?) {
        ql?.close()
        ql?.removeFromSuperview()
        ql = nil
        guard let url else { return }
        view.layoutSubtreeIfNeeded()
        guard qlHost.bounds.width >= 1, qlHost.bounds.height >= 1 else { return }
        guard let v = QLPreviewView(frame: qlHost.bounds, style: .normal) else { return }
        v.autostarts = true
        v.translatesAutoresizingMaskIntoConstraints = false
        qlHost.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: qlHost.topAnchor),
            v.leadingAnchor.constraint(equalTo: qlHost.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: qlHost.trailingAnchor),
            v.bottomAnchor.constraint(equalTo: qlHost.bottomAnchor),
        ])
        view.layoutSubtreeIfNeeded()
        v.previewItem = url as NSURL
        ql = v
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // If an item was focused before the view had a real size, load it now.
        if ql == nil, let f = focused { loadPreview(f.url) }
    }

    // MARK: Keyboard navigation (vim j/k/gg/G + open)

    /// Move the focused item by `delta` (j/k map to ±1), clamped + scrolled.
    func moveFocus(by delta: Int) {
        guard !items.isEmpty else { return }
        let cur = focused.flatMap { items.firstIndex(of: $0) } ?? (delta >= 0 ? -1 : items.count)
        let next = max(0, min(items.count - 1, cur + delta))
        focus(items[next])
        if stripButtons.indices.contains(next) {
            stripButtons[next].scrollToVisible(stripButtons[next].bounds)
        }
    }
    func focusFirst() { guard let f = items.first else { return }; focus(f) }
    func focusLast() { guard let l = items.last else { return }; focus(l) }

    /// Re-focus the first item matching one of `urls` (selection preserved across
    /// a view-mode switch, instead of jumping to the first item). No-op if none match.
    func restoreSelection(_ urls: [URL]) {
        let set = Set(urls.map { $0.standardizedFileURL.path })
        if let item = items.first(where: { set.contains($0.url.standardizedFileURL.path) }) {
            focus(item)
        }
    }
    func openFocused() { if let f = focused { onOpen?(f) } }

    @objc private func thumbClicked(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        focus(items[sender.tag])
    }
    @objc private func thumbDoubleClicked(_ g: NSClickGestureRecognizer) {
        guard let b = g.view as? NSButton, items.indices.contains(b.tag) else { return }
        onOpen?(items[b.tag])
    }
}
