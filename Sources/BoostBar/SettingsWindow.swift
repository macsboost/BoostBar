import AppKit

/// A checkbox that reports the pointer entering and leaving it (Settings ▸ Eyes previews an emotion on hover).
final class HoverCheckbox: NSButton {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); onHover?(true) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); onHover?(false) }
    override func viewWillMove(toWindow w: NSWindow?) {
        if w == nil { onHover?(false) }
        super.viewWillMove(toWindow: w)
    }
}

/// Holds closures for AppKit target/action.
private final class ActionBox: NSObject {
    let fire: (Any?) -> Void
    init(_ fire: @escaping (Any?) -> Void) { self.fire = fire }
    @objc func run(_ sender: Any?) { fire(sender) }
}

/// The rounded, lightly tinted box a group of settings sits in (like System Settings).
private final class CardView: NSView {
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
        }
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }
/// A row indented under the control above it.
private final class IndentRow: NSStackView {}

/// One settings tab: titled cards of controls, each control with a refresher that re-reads its state.
private final class Pane: NSViewController {
    static let width: CGFloat = 900      // wide enough for every tab in the toolbar, and for the widest slider rows
    private static let margin: CGFloat = 24
    private static let cardPad: CGFloat = 14
    private static let labelWidth: CGFloat = 124
    /// Width available to a control inside a card.
    static let innerWidth: CGFloat = width - 2 * margin - 2 * cardPad

    private let stack = NSStackView()
    private var card: NSStackView?
    /// When the section being built only shows some of the time (see `header`).
    private var sectionVisible: (() -> Bool)?
    private var refreshers: [() -> Void] = []
    private var boxes: [ActionBox] = []
    private let build: (Pane) -> Void
    /// Called after a refresh, when rows may have appeared or gone (the window refits itself).
    var onLayout: (() -> Void)?
    /// Folds (see `fold`) that have been opened, by the order they were built in.
    private var openFolds: Set<Int> = []
    private var foldCount = 0
    var hasFolds: Bool { foldCount > 0 }
    /// Shows every fold open (the settings snapshots, to check what's inside them).
    static var expandAll = false

    init(title: String, symbol: String, build: @escaping (Pane) -> Void) {
        self.build = build
        super.init(nibName: nil, bundle: nil)
        self.title = title
        _ = symbol
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: Self.margin, bottom: 22, right: Self.margin)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 480))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        view = scroll
        build(self)
        refresh()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    func refresh() {
        refreshers.forEach { $0() }
        onLayout?()
    }

    /// Shows the scroll bar for a moment when the tab is taller than the window.
    func flashScroller() { (view as? NSScrollView)?.flashScrollers() }

    /// The height this tab needs to show everything.
    var fittingHeight: CGFloat {
        _ = view
        stack.layoutSubtreeIfNeeded()
        return ceil(stack.fittingSize.height)
    }

    /// A retained action target for controls built by hand inside a pane.
    func actionBox(_ f: @escaping (Any?) -> Void) -> ActionBox { box(f) }

    private func box(_ f: @escaping (Any?) -> Void) -> ActionBox {
        let b = ActionBox(f); boxes.append(b); return b
    }

    // MARK: Structure

    /// Starts a new card, under a title. With `visible`, the title and its card only show while that holds.
    func header(_ text: String, visible: (() -> Bool)? = nil) {
        card = nil
        sectionVisible = visible
        let t = NSTextField(labelWithString: text)
        t.font = .systemFont(ofSize: 13, weight: .semibold)
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(18, after: last) }
        let r = NSStackView(views: [t])
        r.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        stack.addArrangedSubview(r)
        stack.setCustomSpacing(6, after: r)
        if let visible { refreshers.append { [weak r] in r?.isHidden = !visible() } }
    }

    /// Starts a card that stays folded away under its title until the title is clicked: for the options that are
    /// rarely changed (colors, backdrops, thresholds), so a tab shows the everyday ones first.
    func fold(_ text: String) {
        card = nil
        let id = foldCount
        foldCount += 1
        let isOpen: () -> Bool = { [weak self] in Pane.expandAll || (self?.openFolds.contains(id) ?? false) }
        sectionVisible = isOpen
        let b = NSButton(title: "▸ " + text, target: nil, action: nil)
        b.isBordered = false
        b.setButtonType(.momentaryChange)
        b.font = .systemFont(ofSize: 13, weight: .medium)
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = "Show or hide these options"
        let bx = box { [weak self] _ in
            guard let self else { return }
            if self.openFolds.contains(id) { self.openFolds.remove(id) } else { self.openFolds.insert(id) }
            self.refresh()
        }
        b.target = bx; b.action = #selector(ActionBox.run(_:))
        let r = NSStackView(views: [b])
        r.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(6, after: last) }
        stack.addArrangedSubview(r)
        stack.setCustomSpacing(6, after: r)
        refreshers.append { [weak self, weak b, weak r] in
            b?.title = (isOpen() ? "▾ " : "▸ ") + text
            // closed, its card is out of the stack, so the title carries the gap to the section below
            if let r { self?.stack.setCustomSpacing(isOpen() ? 6 : 18, after: r) }
        }
    }

    /// Small print under the cards.
    func footnote(_ text: String) {
        card = nil
        sectionVisible = nil
        let t = NSTextField(wrappingLabelWithString: text)
        t.font = .systemFont(ofSize: 11)
        t.textColor = .tertiaryLabelColor
        t.preferredMaxLayoutWidth = Self.width - 2 * Self.margin - 8
        let r = NSStackView(views: [t])
        r.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(10, after: last) }
        stack.addArrangedSubview(r)
    }

    /// The card being filled (a new one if the last was closed).
    private var content: NSStackView {
        if let card { return card }
        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 8
        inner.translatesAutoresizingMaskIntoConstraints = false
        let box = CardView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        let p = Self.cardPad
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: p),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -p),
            box.widthAnchor.constraint(equalToConstant: Self.width - 2 * Self.margin),
        ])
        stack.addArrangedSubview(box)
        if let visible = sectionVisible { refreshers.append { [weak box] in box?.isHidden = !visible() } }
        card = inner
        return inner
    }

    /// A thin line between groups inside one card.
    func divider() {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        let c = content
        if let last = c.arrangedSubviews.last { c.setCustomSpacing(10, after: last) }
        c.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: Self.innerWidth).isActive = true
        c.setCustomSpacing(10, after: line)
    }

    // MARK: Builders

    private func fieldLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.widthAnchor.constraint(equalToConstant: Self.labelWidth).isActive = true
        return l
    }

    func note(_ text: String, indent: Bool = false) {
        let t = NSTextField(wrappingLabelWithString: text)
        t.font = .systemFont(ofSize: 11)
        t.textColor = .secondaryLabelColor
        t.preferredMaxLayoutWidth = Self.innerWidth - (indent ? 20 : 0)
        add(t, indent: indent)
    }

    /// A note whose words follow the app's state.
    func note(indent: Bool = false, get: @escaping () -> String) {
        let t = NSTextField(wrappingLabelWithString: get())
        t.font = .systemFont(ofSize: 11)
        t.textColor = .secondaryLabelColor
        t.preferredMaxLayoutWidth = Self.innerWidth - (indent ? 20 : 0)
        refreshers.append { [weak t] in t?.stringValue = get() }
        add(t, indent: indent)
    }

    @discardableResult
    func check(_ title: String, indent: Bool = false,
               get: @escaping () -> Bool, set: @escaping (Bool) -> Void,
               enabled: (() -> Bool)? = nil, visible: (() -> Bool)? = nil) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        let bx = box { [weak b] _ in if let b { set(b.state == .on) } }
        b.target = bx; b.action = #selector(ActionBox.run(_:))
        refreshers.append { [weak self, weak b] in
            guard let b else { return }
            b.state = get() ? .on : .off
            if let enabled { b.isEnabled = enabled() }
            if let visible { self?.setHidden(b, !visible()) }
        }
        add(b, indent: indent)
        return b
    }

    func popup(_ label: String, items: [String], indent: Bool = false,
               get: @escaping () -> Int, set: @escaping (Int) -> Void,
               trailing: NSView? = nil, enabled: (() -> Bool)? = nil) {
        let l = fieldLabel(label)
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.addItems(withTitles: items)
        let bx = box { [weak p] _ in if let p { set(p.indexOfSelectedItem) } }
        p.target = bx; p.action = #selector(ActionBox.run(_:))
        refreshers.append { [weak p] in
            p?.selectItem(at: get())
            if let enabled { p?.isEnabled = enabled(); (trailing as? NSControl)?.isEnabled = enabled() }
        }
        var views: [NSView] = [l, p]
        if let trailing { views.append(trailing) }
        add(row(views), indent: indent)
    }

    /// A labelled slider with a live read-out of its value, an optional caption and trailing control.
    func slider(_ label: String, min: Double, max: Double, get: @escaping () -> Double, set: @escaping (Double) -> Void,
                value: ((Double) -> String)? = nil, caption: String? = nil, trailing: NSView? = nil,
                enabled: (() -> Bool)? = nil, visible: (() -> Bool)? = nil) {
        let l = fieldLabel(label)
        let s = NSSlider(value: get(), minValue: min, maxValue: max, target: nil, action: nil)
        s.widthAnchor.constraint(equalToConstant: 230).isActive = true
        let readout = NSTextField(labelWithString: "")
        readout.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        readout.alignment = .right
        readout.widthAnchor.constraint(equalToConstant: 58).isActive = true
        let bx = box { [weak s, weak readout] _ in
            guard let s else { return }
            set(s.doubleValue)
            if let value { readout?.stringValue = value(get()) }
        }
        s.target = bx; s.action = #selector(ActionBox.run(_:))
        var views: [NSView] = [l, s]
        if value != nil { views.append(readout) }
        if let caption {
            let c = NSTextField(labelWithString: caption)
            c.font = .systemFont(ofSize: 11); c.textColor = .secondaryLabelColor
            views.append(c)
        }
        if let trailing { views.append(trailing) }
        let r = row(views)
        refreshers.append { [weak self, weak s, weak readout, weak r] in
            s?.doubleValue = get()
            if let value { readout?.stringValue = value(get()) }
            if let enabled { s?.isEnabled = enabled() }
            if let visible, let r { self?.setHidden(r, !visible()) }
        }
        add(r, indent: false)
    }

    func color(_ label: String, get: @escaping () -> NSColor, set: @escaping (NSColor) -> Void,
               trailing: NSView? = nil, visible: (() -> Bool)? = nil) {
        let l = fieldLabel(label)
        let w = NSColorWell(frame: NSRect(x: 0, y: 0, width: 44, height: 24))
        w.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let bx = box { [weak w] _ in if let w { set(w.color) } }
        w.target = bx; w.action = #selector(ActionBox.run(_:))
        var views: [NSView] = [l, w]
        if let trailing { views.append(trailing) }
        let r = row(views)
        refreshers.append { [weak self, weak w, weak r] in
            w?.color = get()
            if let visible, let r { self?.setHidden(r, !visible()) }
        }
        add(r, indent: false)
    }

    /// A meter's backdrop: the dark ← off → light slider, and a tint for the plate with a button back to plain.
    func backdrop(level: @escaping () -> Double, setLevel: @escaping (Double) -> Void, tintKey: String,
                  changed: @escaping () -> Void, visible: (() -> Bool)? = nil) {
        slider("Backdrop", min: -1, max: 1, get: level, set: { setLevel($0); changed() },
               value: { abs($0) < 0.04 ? "Off" : String(format: "%@ %.0f%%", $0 < 0 ? "Dark" : "Light", abs($0) * 100) },
               caption: "dark ← off → light", visible: visible)
        let plain = makeButton("No Tint") { [weak self] in Prefs.setTint(nil, tintKey); changed(); self?.refresh() }
        color("Backdrop tint", get: { Prefs.tint(tintKey) ?? (level() > 0 ? .white : .black) },
              set: { Prefs.setTint($0, tintKey); changed() }, trailing: plain, visible: visible)
    }

    /// A labelled one-line text field; `set` runs when editing ends (Return, Tab, or a click elsewhere).
    func text(_ label: String, placeholder: String = "", width: CGFloat = 300,
              get: @escaping () -> String, set: @escaping (String) -> Void,
              enabled: (() -> Bool)? = nil, visible: (() -> Bool)? = nil) {
        let l = fieldLabel(label)
        let t = NSTextField(string: "")
        t.placeholderString = placeholder
        t.widthAnchor.constraint(equalToConstant: width).isActive = true
        t.lineBreakMode = .byTruncatingTail
        t.usesSingleLineMode = true
        (t.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        let bx = box { [weak t] _ in if let t { set(t.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        t.target = bx; t.action = #selector(ActionBox.run(_:))
        let r = row([l, t])
        refreshers.append { [weak self, weak t, weak r] in
            guard let t else { return }
            if t.currentEditor() == nil { t.stringValue = get() }       // never yank text from under the cursor
            if let enabled { t.isEnabled = enabled() }
            if let visible, let r { self?.setHidden(r, !visible()) }
        }
        add(r, indent: false)
    }

    @discardableResult
    func button(_ title: String, indent: Bool = false, action: @escaping () -> Void) -> NSButton {
        let b = makeButton(title, action: action)
        add(b, indent: indent)
        return b
    }

    /// A row of buttons (or other small views), optionally after a field label.
    func buttons(_ views: [NSView], label: String? = nil) {
        add(row((label.map { [fieldLabel($0)] } ?? []) + views), indent: false)
    }

    /// A tick box to sit beside another control (a popup's `trailing`), shown only while `visible` holds.
    func makeCheck(_ title: String, get: @escaping () -> Bool, set: @escaping (Bool) -> Void, visible: (() -> Bool)? = nil) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        let bx = box { [weak b] _ in if let b { set(b.state == .on) } }
        b.target = bx; b.action = #selector(ActionBox.run(_:))
        refreshers.append { [weak b] in
            b?.state = get() ? .on : .off
            if let visible { b?.isHidden = !visible() }
        }
        return b
    }

    /// A small popup to sit beside another control (a popup's `trailing`), shown only while `visible` holds.
    func makePopup(_ items: [String], get: @escaping () -> Int, set: @escaping (Int) -> Void, visible: (() -> Bool)? = nil) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.addItems(withTitles: items)
        let bx = box { [weak p] _ in if let p { set(p.indexOfSelectedItem) } }
        p.target = bx; p.action = #selector(ActionBox.run(_:))
        refreshers.append { [weak p] in
            p?.selectItem(at: get())
            if let visible { p?.isHidden = !visible() }
        }
        return p
    }

    /// December 2026: the one button a pane wants found: large, in the accent colour, with an SF Symbol before the title.
    @discardableResult
    func prominentButton(_ title: String, symbol: String, indent: Bool = false, enabled: (() -> Bool)? = nil,
                         action: @escaping () -> Void) -> NSButton {
        let b = makeButton(title, action: action)
        b.controlSize = .large
        b.font = .systemFont(ofSize: NSFont.systemFontSize(for: .large), weight: .semibold)
        b.bezelColor = .controlAccentColor      // filled with the accent colour, white title (no Return key: other panes type)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            b.image = img
            b.imagePosition = .imageLeading
            b.imageHugsTitle = true
        }
        if let enabled { refreshers.append { [weak b] in b?.isEnabled = enabled() } }
        add(b, indent: indent)
        return b
    }

    func makeButton(_ title: String, action: @escaping () -> Void) -> NSButton {
        let bx = box { _ in action() }
        let b = NSButton(title: title, target: bx, action: #selector(ActionBox.run(_:)))
        b.bezelStyle = .rounded
        return b
    }

    /// Status text that follows the app's state; the row disappears while it's empty.
    func label(indent: Bool = false, get: @escaping () -> String) {
        let t = NSTextField(wrappingLabelWithString: "")
        t.font = .systemFont(ofSize: 12)
        t.textColor = .secondaryLabelColor
        t.preferredMaxLayoutWidth = Self.innerWidth - (indent ? 20 : 0)
        refreshers.append { [weak self, weak t] in
            guard let t else { return }
            let s = get()
            t.stringValue = s
            self?.setHidden(t, s.isEmpty)
        }
        add(t, indent: indent)
    }

    /// A full-width view of fixed height (a table, an editor).
    func custom(_ v: NSView, height: CGFloat, onRefresh: (() -> Void)? = nil) {
        v.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(v)
        v.heightAnchor.constraint(equalToConstant: height).isActive = true
        v.widthAnchor.constraint(equalToConstant: Self.innerWidth).isActive = true
        if let onRefresh { refreshers.append(onRefresh) }
    }

    /// Any hand-built row, with its own refresher.
    func addRow(_ v: NSView, onRefresh: (() -> Void)? = nil) {
        add(v, indent: false)
        if let onRefresh { refreshers.append(onRefresh) }
    }

    func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 8
        r.alignment = .centerY
        return r
    }

    /// Hides a control (and the indent wrapper it may sit in) so its row closes up.
    func setHidden(_ v: NSView, _ hidden: Bool) {
        if let w = v.superview as? IndentRow { w.isHidden = hidden }
        v.isHidden = hidden
    }

    private func add(_ v: NSView, indent: Bool) {
        if indent {
            let r = IndentRow(views: [v])
            r.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
            content.addArrangedSubview(r)
        } else {
            content.addArrangedSubview(v)
        }
    }
}

/// Tabs that tell the window when the selection changes, so it can fit itself to the tab.
private final class Tabs: NSTabViewController {
    var onSelect: (() -> Void)?
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        onSelect?()
    }
}

/// BoostBar ▸ Settings… — every option, grouped in tabs.
final class SettingsWindow: NSObject, NSWindowDelegate {
    /// The tab with Keep Awake and the hot corners (and, outside the App Store edition, scroll reversing).
    #if APPSTORE
    static let sleepTab = "Sleep"
    #else
    static let sleepTab = "Sleep & Scrolling"
    #endif
    private unowned let app: AppDelegate
    private var window: NSWindow?
    private var tabs: Tabs?
    /// Which saver the Screen Saver tab opens on (the settings snapshots set it).
    static var initialSaver = 0
    private var panes: [Pane] = []
    private var drivesTable: DiskDrivesTable?
    private var observer: NSObjectProtocol?
    private var weatherObserver: NSObjectProtocol?

    init(app: AppDelegate) {
        self.app = app
        super.init()
        observer = NotificationCenter.default.addObserver(forName: .boostBarStateChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
        weatherObserver = NotificationCenter.default.addObserver(forName: .boostBarWeatherReading, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.panes.forEach { if $0.title == "Weather", $0.isViewLoaded { $0.refresh() } }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let weatherObserver { NotificationCenter.default.removeObserver(weatherObserver) }
    }

    func show(tab: String? = nil) {
        let w = window ?? makeWindow()
        window = w
        if let tab, let tabs, let i = panes.firstIndex(where: { $0.title == tab }) { tabs.selectedTabViewItemIndex = i }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        if !w.isVisible { fit(animated: false); w.center() }
        w.makeKeyAndOrderFront(nil)
    }

    func refresh() {
        guard window?.isVisible == true else { return }
        drivesTable?.reload()
        panes.forEach { if $0.isViewLoaded { $0.refresh() } }
    }

    /// Sizes the window to the selected tab (up to the screen's height; a taller tab scrolls), keeping its top edge put.
    private var fitting = false
    private func fit(animated: Bool) {
        guard !fitting, let w = window, let tabs, panes.indices.contains(tabs.selectedTabViewItemIndex) else { return }
        fitting = true; defer { fitting = false }
        let pane = panes[tabs.selectedTabViewItemIndex]
        let screen = (w.screen ?? NSScreen.main)?.visibleFrame
        let room = screen?.height ?? 900
        let chrome = w.frame.height - w.contentLayoutRect.height
        let h = min(pane.fittingHeight, max(320, room - chrome - 16))
        var f = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Pane.width, height: h))
        f.size.height = min(f.height, room)
        f.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - f.height)
        // Keep the whole window on screen: a tall tab used to grow down past the bottom edge (or under the Dock), which
        // put its last rows out of reach with nothing to scroll. Now it moves up, and what still doesn't fit scrolls.
        if let screen {
            if f.minY < screen.minY { f.origin.y = screen.minY }
            if f.maxY > screen.maxY { f.origin.y = screen.maxY - f.height }
        }
        if f != w.frame {
            w.setFrame(f, display: true, animate: animated && w.isVisible)
            pane.flashScroller()
        }
    }

    /// Renders every tab to PNGs in `dir` (run with --snapshot-settings; used to check the layout in CI).
    func snapshot(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func shoot(_ name: String) {
            guard let w = window, let v = w.contentView else { return }
            fit(animated: false)
            v.layoutSubtreeIfNeeded(); w.displayIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            let img = NSImage(size: v.bounds.size)
            img.lockFocus()
            NSColor.windowBackgroundColor.setFill(); v.bounds.fill()
            rep.draw(in: v.bounds)
            img.unlockFocus()
            if let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t), let png = r.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
                print("settings snapshot", name, Int(v.bounds.width), "x", Int(v.bounds.height))
            }
        }
        // the menu bar pieces too, on a light and a dark bar, at 4x so the tiny gauge can be judged
        for (name, dark) in [("menubar_light", false), ("menubar_dark", true)] {
            for (k, load) in [0.08, 0.45, 0.93].enumerated() {
                for style in 0...1 {
                    let v = StatusGraphView(frame: .zero)
                    v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    v.showNetwork = true; v.showBattery = true; v.showDisks = true; v.showEyes = true; v.eyeSize = 2
                    v.battery = BatteryReading(watts: [-8.4, 42, -23.5][k], percent: 70, externalConnected: k == 1, isCharging: k == 1, fullyCharged: false); v.leds = [.init(key: "a", color: .systemGreen)]; v.ledSize = 1
                    v.showCPU = true; v.cpuStyle = style; v.cpu = load; v.cpuBackdrop = [-0.7, 0, 0.7][k]
                    v.showGPU = true; v.gpuMemory = [0.2, 0.55, 0.9][k]
                    v.gpuStyle = 1 - style; v.gpuLevel = load
                    v.netPlate = v.cpuPlate
                    v.gpuPlate = k == 2 ? v.cpuPlate : .init(level: v.cpuBackdrop == 0 ? -0.6 : v.cpuBackdrop, tint: NSColor(hex: "#1F6BFF"))
                    v.gpu = (0..<30).map { i -> Double in
                        let wave: Double = 0.3 * sin(Double(i) * 0.55 + Double(k))
                        let spike: Double = i % 9 == 4 ? 0.3 : 0
                        return min(1.0, max(0.0, load + wave + spike))
                    }
                    v.cpuCores = (0..<10).map { min(1, max(0.02, load + 0.35 * sin(Double($0) * 1.7 + Double(k)))) }
                    if style == 1 {
                        v.cpuPeaks = v.cpuCores.enumerated().map { i, c -> Double in
                            let extra: Double = 0.12 + 0.1 * Double(i % 3)
                            return min(1.0, c + extra)
                        }
                    }
                    v.showMemory = true; v.memoryStyle = k; v.memoryPressure = [1, 2, 4][k]; v.memorySwap = [0, 0.3, 0.8][k]
                    v.memory = (0..<30).map { i -> Double in min(1, 0.35 + 0.25 * Double(k) + 0.05 * sin(Double(i) * 0.4)) }
                    v.memoryLevel = v.memory.last ?? 0
                    v.memPlate = .init(level: -0.6, tint: NSColor(hex: "#2E9E5B"))
                    v.showThermal = true; v.thermalTop = ["48°", "84°", "99°"][k]; v.thermalBottom = ["FAN OFF", "2.4k rpm", "GPU 71°"][k]
                    v.thermalHeat = [0, 0.47, 0.97][k]
                    v.thermalSpark = k == 1 ? (0..<30).map { 0.5 + 0.3 * sin(Double($0) * 0.3) } : []
                    v.showBoost = style == 1; v.boostLevel = 1 - load; v.boostLabel = "NET"; v.boostPlate = v.cpuPlate
                    // the weather tile on three rungs of its ladder: plain, lightning (tinted, with a dot), a warning
                    v.showWeather = true
                    v.weatherSymbol = [style == 1 ? "moon.stars.fill" : "cloud.sun.fill", "bolt.fill", "tornado"][k]
                    v.weatherText = ["72°", "4mi", "TOR"][k]
                    v.weatherTint = v.weatherColor(([.plain, .yellow, .red] as [WeatherTint])[k])
                    v.weatherDot = k == 1; v.weatherDim = k == 0 && style == 1
                    v.alertBadge = k == 2
                    v.gaugeLabels = k != 0
                    if k == 2 { v.gpuStyle = 2; v.cpuStyle = 2; v.gpuBarColor = .systemBlue; v.memBarColor = .systemPurple }
                    v.verticalLabels = k == 1
                    v.up = (0..<30).map { 2000 + 9000 * abs(sin(Double($0) * 0.4)) }; v.down = (0..<30).map { 40000 * abs(cos(Double($0) * 0.3)) }
                    v.upText = "12 KB/s"; v.downText = "340 KB/s"
                    v.noInternet = k != 0; if k == 2 { v.netDisplay = 3 }      // the no-internet glow, on the graph and on the slim bar
                    let w = v.layoutSegments(height: 22)
                    v.frame = NSRect(x: 0, y: 0, width: w, height: 22)
                    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w) * 4, pixelsHigh: 88, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
                    rep.size = v.bounds.size
                    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                        (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill(); v.bounds.fill()
                        NSGraphicsContext.restoreGraphicsState()
                    }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)_\(k)_\(style).png"))
                    }
                    // the same bar split into its two menu bar items (painted through the slices, with a gap where the
                    // two meet), and squeezed to fit: no labels, slim bars, then with three pieces put away
                    if k == 1, style == 0 {
                        func save(_ view: NSView, _ file: String) {
                            let b = view.bounds
                            guard b.width >= 1, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width) * 4, pixelsHigh: 88, bitsPerSample: 8,
                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
                            rep.size = b.size
                            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                                (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill(); b.fill()
                                NSGraphicsContext.restoreGraphicsState()
                            }
                            view.cacheDisplay(in: b, to: rep)
                            if let png = rep.representation(using: .png, properties: [:]) {
                                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file + ".png"))
                            }
                        }
                        v.alertBadge = true
                        let sw = v.layoutSegments(height: 22)
                        v.frame = NSRect(x: 0, y: 0, width: sw, height: 22)
                        // before the room beside the notch is known (a break near the middle), then with 260 and 120 points of it
                        for (budget, file) in [(nil, "split"), (260, "split260"), (120, "split120")] as [(CGFloat?, String)] {
                            v.splitBudget = budget
                            let box = NSView(frame: .zero)
                            box.appearance = v.appearance
                            var x: CGFloat = 0
                            for slot in v.slots(totalWidth: sw) {
                                let piece = BarSliceView(frame: NSRect(x: x, y: 0, width: BarSliceView.length(for: slot.spans), height: 22))
                                piece.master = v
                                piece.spans = slot.spans
                                box.addSubview(piece)
                                x = piece.frame.maxX + 8
                            }
                            box.frame = NSRect(x: 0, y: 0, width: max(1, x - 8), height: 22)
                            save(box, "\(name)_\(file)")
                        }
                        v.splitBudget = nil
                        v.alertBadge = false
                        // the network as a slim bar (upload up, download down from a black middle line)
                        let nd = v.netDisplay
                        v.netDisplay = 3
                        v.frame = NSRect(x: 0, y: 0, width: v.layoutSegments(height: 22), height: 22)
                        save(v, "\(name)_netbar")
                        v.netDisplay = nd
                        for c in [1, 2, 5] {
                            v.compact = c
                            v.frame = NSRect(x: 0, y: 0, width: v.layoutSegments(height: 22), height: 22)
                            save(v, "\(name)_compact\(c)")
                        }
                        v.compact = 0
                    }
                }
            }
        }
        // the weather hover panel (a made-up storm; the radar shows its placeholder), at 2x on the panel's dark backing
        do {
            let c = WeatherCenter.sampleHover()
            let size = HoverChartView.preferredSize(for: c)
            let v = HoverChartView(frame: NSRect(origin: .zero, size: size))
            v.appearance = NSAppearance(named: .darkAqua)
            v.content = c
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = size
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                    NSColor(white: 0.14, alpha: 1).setFill(); v.bounds.fill()
                    NSGraphicsContext.restoreGraphicsState()
                }
                v.cacheDisplay(in: v.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("weather_hover.png"))
                }
            }
        }
        // every emotion, large eyes at 6x, on a dark and a light bar
        for lash in 0...2 { for dark in [true, false] {
            let faces: [(String, EyeFace, Bool)] = [("plain", EyeFace(), false)] + Emotion.allCases.flatMap { e -> [(String, EyeFace, Bool)] in
                var f = EyeFace.pose(e, level: 0.7)
                if e == .hearts { var g = f; g.symbol = 2; return [(e.rawValue, f, false), ("dollar", g, false)] }
                if e == .startled { f.lift = 1.5 }
                return [(e.rawValue, f, false)]
            }
            let cellW = 48, scale = 6
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cellW * faces.count * scale, pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = NSSize(width: cellW * faces.count, height: 22)
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
            (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(x: 0, y: 0, width: cellW * faces.count, height: 22).fill()
            NSGraphicsContext.restoreGraphicsState()
            for (k, item) in faces.enumerated() {
                let v = StatusGraphView(frame: .zero)
                v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                v.showNetwork = false; v.showBattery = false; v.showDisks = false; v.showCPU = false; v.showGPU = false
                v.showEyes = true; v.eyeSize = 2; v.lashes = lash
                v.eyeFace = item.1
                v.pupilOffsets = item.0 == "sad" || item.0 == "sleepy" ? [CGPoint(x: 0, y: -2.5), CGPoint(x: 0, y: -2.5)] : [CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 0)]
                let w = v.layoutSegments(height: 22)
                v.frame = NSRect(x: 0, y: 0, width: w, height: 22)
                guard let one = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: one)
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                one.draw(in: NSRect(x: CGFloat(k * cellW) + (CGFloat(cellW) - w) / 2, y: 0, width: w, height: 22))
                NSGraphicsContext.restoreGraphicsState()
            }
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("menubar_emotions\(lash == 0 ? "" : lash == 1 ? "_natural" : "_fake")_\(dark ? "dark" : "light").png"))
            }
        } }
        // the Santa hat: each eye size at rest, then the pom swung in and out, a single eye, lashes, a few moods; dark and light bars
        for dark in [true, false] {
            var startled = EyeFace.pose(.startled); startled.lift = 1.5
            let cells: [(size: Int, swing: CGFloat, single: Bool, lash: Int, pirate: Bool, face: EyeFace)] = [
                (0, 0, false, 0, false, EyeFace()), (1, 0, false, 0, false, EyeFace()), (2, 0, false, 0, false, EyeFace()),
                (2, -1.1, false, 0, false, EyeFace()), (2, 0.35, false, 0, false, EyeFace()), (1, -0.6, true, 0, false, EyeFace()),
                (2, 0, false, 2, false, EyeFace()), (2, 0, false, 0, true, EyeFace()), (2, 0, false, 0, false, EyeFace.pose(.sleepy, level: 0.7)),
                (2, 0, false, 0, false, EyeFace.pose(.happy)), (1, 0, false, 0, false, startled),
            ]
            let cellW = 56, scale = 6, barH = 24
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cellW * cells.count * scale, pixelsHigh: barH * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = NSSize(width: cellW * cells.count, height: barH)
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
            (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(x: 0, y: 0, width: cellW * cells.count, height: barH).fill()
            NSGraphicsContext.restoreGraphicsState()
            for (k, c) in cells.enumerated() {
                let v = StatusGraphView(frame: .zero)
                v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                v.showNetwork = false; v.showBattery = false; v.showDisks = false; v.showCPU = false; v.showGPU = false
                v.showEyes = true; v.eyeSize = c.size; v.singleEye = c.single; v.lashes = c.lash; v.pirate = c.pirate
                v.santaMode = 1; v.santaSwing = c.swing
                v.eyeFace = c.face
                v.pupilOffsets = [CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 0)]
                let w = v.layoutSegments(height: CGFloat(barH))
                v.frame = NSRect(x: 0, y: 0, width: w, height: CGFloat(barH))
                guard let one = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: one)
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                one.draw(in: NSRect(x: CGFloat(k * cellW) + (CGFloat(cellW) - w) / 2, y: 0, width: w, height: CGFloat(barH)))
                NSGraphicsContext.restoreGraphicsState()
            }
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("menubar_santa_\(dark ? "dark" : "light").png"))
            }
        }
        #if !APPSTORE
        // the paperclip's looks: linked by network (white), Bluetooth alone (blue), a copy to paste (green), mid-transfer
        clipLooks: do {
            let looks: [(String?, Bool, (Double, String, String, Double)?)] = [("network", false, nil), ("bluetooth", false, nil),
                                                                               ("network", true, nil), ("network", false, (0.45, "recv", "active", 2_400_000))]
            let barH = 24, cellW = 80
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cellW * looks.count * 3, pixelsHigh: barH * 3, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = NSSize(width: cellW * looks.count, height: barH)     // points first, then the context: 3 pixels a point
                guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { break clipLooks }
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                NSColor(white: 0.13, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: cellW * looks.count, height: barH).fill()
                NSGraphicsContext.restoreGraphicsState()
                for (k, look) in looks.enumerated() {
                    let v = StatusGraphView(frame: .zero)
                    v.appearance = NSAppearance(named: .darkAqua)
                    v.showNetwork = false; v.showBattery = false; v.showDisks = false; v.showEyes = false; v.showCPU = false
                    v.showGPU = false; v.showMemory = false; v.showThermal = false; v.showBoost = false; v.showWeather = false; v.showLights = false
                    v.showClip = true; v.clipLink = look.0; v.clipGlow = look.1; v.clipBar = look.2
                    let w = v.layoutSegments(height: CGFloat(barH))
                    v.frame = NSRect(x: 0, y: 0, width: w, height: CGFloat(barH))
                    // a clear picture of its own at 3x (the caching rep comes back opaque white off screen)
                    guard let one = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(w)) * 3, pixelsHigh: barH * 3, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                     bytesPerRow: 0, bitsPerPixel: 0) else { continue }
                    one.size = v.bounds.size
                    v.cacheDisplay(in: v.bounds, to: one)
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
                    one.draw(in: NSRect(x: CGFloat(k * cellW) + (CGFloat(cellW) - w) / 2, y: 0, width: w, height: CGFloat(barH)),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                }
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("clip_states.png"))
                }
            }
        }
        // ClipBridge's radar sweep, with no machines: the beam and its wake
        do {
            let v = ClipRadarSweepSnapshot(frame: NSRect(x: 0, y: 0, width: 240, height: 240))
            v.appearance = NSAppearance(named: .darkAqua)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 480, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            if let rep {
                rep.size = v.bounds.size
                v.cacheDisplay(in: v.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("radar_sweep.png"))
                }
            }
        }
        #endif
        // one pass per screen saver
        let saverScenes = BundledSaver.all.map(\.scene)
        for saver in saverScenes.indices {
            Self.initialSaver = saver
            window = nil; tabs = nil
            let w = makeWindow(); window = w
            w.makeKeyAndOrderFront(nil)
            w.layoutIfNeeded()
            if let tb = w.toolbar { print("settings toolbar: \(tb.visibleItems?.count ?? -1) of \(tb.items.count) items visible") }
            for (i, p) in panes.enumerated() {
                let screenSaver = p.title == "Screen Saver"
                if saver > 0 && !screenSaver { continue }
                tabs?.selectedTabViewItemIndex = i
                let name = (p.title ?? "tab").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "&", with: "")
                shoot(name + (screenSaver ? "_\(saverScenes[saver])" : ""))
                if p.hasFolds {                       // and once more with every fold open
                    Pane.expandAll = true; p.refresh()
                    shoot(name + "_open")
                    Pane.expandAll = false; p.refresh()
                }
            }
            w.orderOut(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let tabs = Tabs()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = []
        self.tabs = tabs

        panes = makePanes()
        let symbols: [String: String] = [
            "General": "gearshape", "Menu Bar": "menubar.rectangle", "CPU & GPU": "gauge.with.needle", "System": "memorychip",
            "Network & Disks": "network", "Weather": "cloud.sun", "Alerts": "bell.badge", "Eyes": "eyes", "Screen Saver": "airplane",
            Self.sleepTab: "moon.zzz", "Lights": "lightbulb", "ClipBridge": "paperclip",
        ]
        tabs.onSelect = { [weak self] in self?.fit(animated: true) }
        for p in panes {
            p.onLayout = { [weak self, weak p] in
                guard let self, let p, let t = self.tabs, self.panes.indices.contains(t.selectedTabViewItemIndex),
                      self.panes[t.selectedTabViewItemIndex] === p else { return }
                self.fit(animated: false)
            }
            let item = NSTabViewItem(viewController: p)
            item.label = p.title ?? ""
            item.image = NSImage(systemSymbolName: symbols[p.title ?? ""] ?? "circle", accessibilityDescription: p.title)
            tabs.addTabViewItem(item)
        }

        let w = NSWindow(contentViewController: tabs)
        w.title = "BoostBar Settings"
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: Pane.width, height: 480))
        return w
    }

    // MARK: Tabs

    /// Ten tabs, by what you'd go looking for: the app itself, the menu bar as a whole, then each group of meters, then
    /// the extras. Options that are rarely touched (the gauge backdrop, network colors, weather thresholds) sit in folds
    /// that open on a click.
    private func makePanes() -> [Pane] {
        var list: [Pane] = []
        let app = self.app

        /// The slim bar's one-color option (otherwise it runs through `auto`).
        func barColor(_ p: Pane, _ key: String, auto: String, isBar: @escaping () -> Bool) {
            p.check("Use one color for the bar (otherwise \(auto))", get: { Prefs.barColor(key) != nil },
                    set: { Prefs.setBarColor(key, $0 ? NSColor(hex: "#35C759") : nil); app.applySettings(); p.refresh() },
                    visible: isBar)
            p.color("Bar color", get: { Prefs.barColor(key) ?? .systemGreen }, set: { Prefs.setBarColor(key, $0); app.applySettings() },
                    visible: { isBar() && Prefs.barColor(key) != nil })
        }

        // General: the app itself
        list.append(Pane(title: "General", symbol: "gearshape") { p in
            p.header("Startup")
            p.check("Start BoostBar when I log in", get: { LoginItem.isEnabled }, set: { _ in app.toggleLaunchAtLogin() })
            p.label(indent: true) { LoginItem.needsApproval ? "Waiting for approval in System Settings ▸ General ▸ Login Items" : "" }
            #if !APPSTORE
            p.header("Updates")
            p.check("Check for updates automatically (at start and once a day)", get: { Prefs.checkOnLaunch }, set: { Prefs.checkOnLaunch = $0 })
            p.check("Install updates automatically", indent: true, get: { Prefs.autoUpdate }, set: { Prefs.autoUpdate = $0 })
            p.note("A newer version found at startup is downloaded, checked against Apple's notarization and the MacsBoost signature, swapped in and relaunched, with no prompt.", indent: true)
            p.buttons([p.makeButton("Check Now") { app.checkForUpdates() }, p.makeButton("BoostBar on GitHub") { app.openGitHub() }])
            #else
            p.header("App Store Edition")
            p.note("Updates arrive through the App Store. A few features of the full version need deeper access to your Mac than App Store apps are given, so they aren't in this edition.")
            p.buttons([p.makeButton("What's Different in This Edition…") { app.showEditionNotice() }])
            #endif
            p.header("Privacy")
            p.check("Share anonymous install count", get: { InstallPing.isEnabled }, set: { _ in app.toggleInstallPing() })
            p.note("Sends biz-cord.com a random ID, the BoostBar version, macOS version and CPU type, once per version. No personal info.", indent: true)
            p.header("About")
            p.buttons([p.makeButton("About BoostBar…") { app.showAbout() },
                       p.makeButton("Buy Mac an Energy Drink ⚡") { app.showAbout() }])
        })

        // Menu Bar: what applies to every piece
        list.append(Pane(title: "Menu Bar", symbol: "menubar.rectangle") { p in
            p.header("Layout")
            p.note("To rearrange the pieces, drag one left or right along the menu bar itself. Each piece is switched on in its own tab.")
            p.button("Reset Order") { app.resetOrder() }
            p.divider()
            p.check("Label the pieces with stacked text: NET, BAT, CPU, HDD", get: { Prefs.verticalLabels },
                    set: { Prefs.verticalLabels = $0; app.applySettings() })
            p.check("Name the boost gauges inside the dial: CPU, GPU, MEM", get: { Prefs.gaugeLabels },
                    set: { Prefs.gaugeLabels = $0; app.applySettings() })
            p.fold("Gauge Backdrop")
            p.backdrop(level: { Prefs.cpuBackdrop }, setLevel: { Prefs.cpuBackdrop = $0 }, tintKey: Prefs.K.cpuBackdropTint,
                       changed: { app.applySettings() })
            p.note("The plate behind every gauge and chart (CPU, GPU, memory, the extra gauge and the network graph) so they stand out on a busy menu bar. One setting serves them all.")
            p.fold("Around the Notch")
            p.note("On a MacBook with a notch, the bar sits right of the notch in one piece while it fits. Drag a piece to the left of the notch and it stays there; drag it back to the right and it stays there, when there is room. If the right side gets too crowded, pieces spill over to the left by themselves, from the left end of the bar, and come back when there is room. The last piece always stays on the right. Reset Order puts everything back on the right.")
            #if !APPSTORE
            p.note("To keep the pieces left of the notch in view, BoostBar holds them there itself (macOS 27 would fold them away behind its expand button). They step aside in full screen, while the menu bar is hidden, and when the front app's menus reach them. This needs the Accessibility permission, to see how far those menus reach; until it is allowed, macOS decides when the left pieces show.")
            p.label {
                AppDelegate.axAllowed ? "✓ Accessibility permission granted" : "Needs Accessibility permission (Privacy & Security ▸ Accessibility)"
            }
            p.button("Show Me Where to Turn It On…") { PermissionGuide.shared.show() }
            #endif
            p.check("Squeeze the bar to fit beside the notch", get: { Prefs.fitBar },
                    set: { Prefs.fitBar = $0; app.applySettings(); p.refresh() })
            p.note("Before anything spills over to the left of the notch, the bar slims down: first the stacked labels go, then dials and charts become slim bars. It grows back when there is room, such as on an external display.", indent: true)
            p.slider("Notch clearance", min: 0, max: 120, get: { Prefs.notchClearance }, set: { Prefs.notchClearance = $0.rounded(); app.notchClearanceChanged() },
                     value: { String(format: "%.0f pt", $0) })
            p.note("Space kept between the notch and the bar: macOS 27 puts its » button there when anything overflows. If macOS puts the whole bar away anyway, BoostBar keeps a little more clear by itself; changing this starts that over.", indent: true)
            p.label(indent: true) { app.fitSummary }
            var copyLog: NSButton?
            copyLog = p.button("Copy Bar Log", indent: true) {
                app.copyBarLog()
                copyLog?.title = "Copied. Paste It into a Message"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { copyLog?.title = "Copy Bar Log" }
            }
            p.note("Records where the bar sits and every change it makes. If the bar misbehaves, press this afterwards and paste the result to whoever is helping.", indent: true)
            p.header("Extra Boost Gauge")
            p.check("Show an extra boost gauge", get: { Prefs.showBoost }, set: { Prefs.showBoost = $0; app.applySettings() })
            let metrics = BoostMetric.offered
            p.popup("Reads", items: metrics.map(\.title), get: { metrics.firstIndex(of: Prefs.boostMetric) ?? 0 },
                    set: { Prefs.boostMetric = metrics[$0]; app.applySettings() }, enabled: { Prefs.showBoost })
            p.note("The CPU's half-round gauge, reading whatever you pick. Hover over it for that reading's graph.")
            p.header("Hover Graphs")
            p.popup("Reach back", items: ["5 minutes (10 for the battery)", "15 minutes", "1 hour"],
                    get: { [5, 15, 60].firstIndex(of: Prefs.hoverMinutes) ?? 0 }, set: { Prefs.hoverMinutes = [5, 15, 60][$0] })
            p.check("List the busiest apps in the CPU, GPU, memory and network panels", get: { Prefs.topApps }, set: { Prefs.topApps = $0 })
            #if !APPSTORE
            p.check("List Bluetooth devices' batteries in the battery panel", get: { Prefs.bluetoothBatteries }, set: { Prefs.bluetoothBatteries = $0 })
            #endif
            p.buttons([p.makeButton("Export the Last Hour as CSV…") { app.exportHistory() }])
            p.note("Hover over any piece for its graph. BoostBar keeps the last hour of readings in memory (CPU, GPU, memory, swap, network, battery and temperatures, one a second) and writes nothing to disk unless you export it.")
        })

        // CPU & GPU
        list.append(Pane(title: "CPU & GPU", symbol: "gauge.with.needle") { p in
            p.header("CPU Meter")
            p.check("Show CPU meter", get: { Prefs.showCPU }, set: { Prefs.showCPU = $0; app.applySettings() })
            p.popup("Style", items: ["Boost gauge (half-round, with a needle)", "Spectrum analyzer (a bar per core)", "Single bar (slim)"],
                    get: { Prefs.cpuStyle }, set: { Prefs.cpuStyle = $0; app.applySettings(); p.refresh() })
            barColor(p, "cpu", auto: "green to red by load", isBar: { Prefs.cpuStyle == 2 })
            // a logarithmic scale: each step along the slider multiplies the rate, so 1–5 Hz gets as much room as 10–60 Hz
            let lo = 1.0, hi = 60.0
            let fromSlider: (Double) -> Double = { s in
                let r = lo * pow(hi / lo, s)
                return r < 2 ? (r * 4).rounded() / 4 : r < 10 ? (r * 2).rounded() / 2 : r.rounded()
            }
            p.slider("Update rate", min: 0, max: 1, get: { log(Prefs.cpuRate / lo) / log(hi / lo) },
                     set: { Prefs.cpuRate = fromSlider($0); app.applySettings() },
                     value: { s in let r = fromSlider(s); return r == r.rounded() ? String(format: "%.0f Hz", r) : String(format: "%g Hz", r) },
                     caption: "1 a second … 60 a second")
            p.slider("Peak hold", min: 0, max: 10, get: { Prefs.cpuPeakHold }, set: { Prefs.cpuPeakHold = ($0 * 2).rounded() / 2; app.applySettings(); p.refresh() },
                     value: { $0 < 0.2 ? "Off" : String(format: "%g s", ($0 * 2).rounded() / 2) }, caption: "how long peaks stay",
                     visible: { Prefs.cpuStyle == 1 })
            p.note("The gauge reads all cores together: green at idle, through yellow and orange, to red at full boost. The needle and bars glide between readings; at 20 Hz and above the meter also redraws that often (up to 60 frames a second), which uses a little more power.")
            p.note("Hover over the meter for a chart (user load above, system below) with the busiest core and the apps using the most CPU (100% = one core flat out). The chart is sampled once a second whatever the update rate.")

            p.header("GPU Meter")
            p.check("Show GPU meter", get: { Prefs.showGPU }, set: { Prefs.showGPU = $0; app.applySettings() })
            p.popup("Style", items: ["History chart (with a memory strip)", "Boost gauge (half-round, with a needle)", "Single bar (slim)"],
                    get: { Prefs.gpuStyle }, set: { Prefs.gpuStyle = $0; app.applySettings(); p.refresh() })
            barColor(p, "gpu", auto: "green to red by load", isBar: { Prefs.gpuStyle == 2 })
            p.note("The CPU meter's twin, as wide as the spectrum analyzer: an amber chart of the last 30 seconds of GPU load, with a teal strip beside it that fills with the memory the GPU has in use, or the same boost gauge as the CPU's. It reads once a second. Hover over it for a chart of load and memory.")
        })

        // System: memory, temperature and fans, battery
        list.append(Pane(title: "System", symbol: "memorychip") { p in
            p.header("Memory Meter")
            p.check("Show memory meter", get: { Prefs.showMemory }, set: { Prefs.showMemory = $0; app.applySettings() })
            p.popup("Style", items: ["History chart (with a swap strip)", "Boost gauge (half-round, with a needle)", "Single bar (slim)"],
                    get: { Prefs.memoryStyle }, set: { Prefs.memoryStyle = $0; app.applySettings(); p.refresh() })
            barColor(p, "memory", auto: "green, yellow or red by pressure", isBar: { Prefs.memoryStyle == 2 })
            p.note("The chart shows how much memory is in use over the last 30 seconds, coloured by memory pressure (green, yellow, then red, as in Activity Monitor) with a purple strip beside it for swap in use. The gauge and the bar show memory in use right now. Hover over the meter for memory above and swap below, with app, wired, compressed and cached memory and the apps using the most (only your own: system processes can't be read without admin rights).")

            p.header("Temperature and Fans")
            p.check("Show temperature", get: { Prefs.showThermal }, set: { Prefs.showThermal = $0; app.applySettings() },
                    enabled: { app.thermalAvailable })
            p.popup("Second line", items: ["Fan speed (“CPU” on a Mac without fans)", "GPU temperature", "Just the label"],
                    get: { Prefs.thermalSecond }, set: { Prefs.thermalSecond = $0; app.applySettings() }, enabled: { app.thermalAvailable })
            p.check("Sparkline of the last 30 seconds", get: { Prefs.thermalSpark }, set: { Prefs.thermalSpark = $0; app.applySettings() },
                    enabled: { app.thermalAvailable })
            p.popup("Units", items: ["Celsius (°C)", "Fahrenheit (°F)"], get: { Prefs.fahrenheit ? 1 : 0 },
                    set: { Prefs.fahrenheit = $0 == 1; app.applySettings(); p.refresh() })
            p.label { app.thermalSummary }
            p.note("The top line is the hottest CPU sensor: amber past 70 °C, red toward 100 °C. At the Running hot temperature (Settings ▸ Alerts) the eyes start to sweat. Hover over the readout for the CPU and GPU temperatures (or the fan) over time, each fan's speed and range, and macOS's own thermal state.")

            p.header("Battery")
            p.check(BatteryMonitor.hasBattery ? "Show battery power (watts in / out)" : "Show battery power (this Mac has no battery)",
                    get: { BatteryMonitor.hasBattery && Prefs.showBattery },
                    set: { Prefs.showBattery = $0; app.applySettings() },
                    enabled: { BatteryMonitor.hasBattery })
            p.note("Green IN = charging, orange OUT = running on battery. Hover over the readout for a power chart (charging above, discharging below) with the time to full or empty, cycle count and battery health.")
        })

        // Network & Disks: what's moving
        list.append(Pane(title: "Network & Disks", symbol: "network") { [weak self] p in
            guard let self else { return }
            p.header("Network Speed")
            p.check("Show network speed", get: { Prefs.showNetwork }, set: { Prefs.showNetwork = $0; app.applySettings() })
            p.popup("Display", items: ["Graph and numbers", "Graph only", "Numbers only", "Slim bar (upload up, download down)"],
                    get: { Prefs.netDisplay }, set: { Prefs.netDisplay = $0; app.applySettings(); p.refresh() })
            p.popup("Smallest unit", items: ["KB/s (steps up to MB/s, GB/s when faster)", "MB/s (steps up to GB/s when faster)"],
                    get: { Prefs.netUnit == .mega ? 1 : 0 }, set: { Prefs.netUnit = $0 == 1 ? .mega : .auto; app.applySettings() },
                    enabled: { Prefs.netDisplay == 0 || Prefs.netDisplay == 2 })   // the numbers' unit: nothing to set without numbers
            p.check("Show bits per second (Kb/s, Mb/s) instead of bytes", get: { Prefs.useBits }, set: { Prefs.useBits = $0; app.applySettings() })
            p.check("Show this Mac's address, VPN and latency in the network panel", get: { Prefs.netDetails }, set: { Prefs.netDetails = $0 })
            p.popup("Latency to", items: LatencyTarget.presets, get: { Prefs.latencyPreset }, set: { Prefs.latencyPreset = $0; p.refresh() },
                    enabled: { Prefs.netDetails })
            p.text("Address", placeholder: "a name or address, e.g. example.com, 192.168.1.1, myserver.local:22", width: 340,
                   get: { Prefs.latencyAddress }, set: { Prefs.latencyAddress = $0 }, visible: { Prefs.latencyPreset == 4 })
            p.note("The latency is how long that address takes to answer a connection, checked every 5 seconds only while the panel is open. A name or address alone is tried on port 443, then 80; add a port (host:22) to use another. The no-internet check always uses biz-cord.com.", indent: true)
            p.check("Glow red when there's no internet", get: { Prefs.netInternetGlow }, set: { Prefs.netInternetGlow = $0; app.applySettings() })
            p.note("A red glow around the network graph or bar while the internet can't be reached. BoostBar asks biz-cord.com for a few hundred bytes when the network changes and every 5 minutes after that (every minute while it's failing).", indent: true)
            p.popup("Connections", items: ["Combined (all connections together)", "Separate (one each for LAN, Wi‑Fi, …)"],
                    get: { Prefs.netSplit ? 1 : 0 }, set: { Prefs.netSplit = $0 == 1; app.applySettings() })
            p.label { app.networkSummary() }
            p.note("Hover over the readout for a chart of upload above and download below, with the totals sent and received and the Wi‑Fi network. With separate connections, each one has its own chart.")
            p.fold("Network Colors")
            p.color("Upload", get: { Prefs.upColor }, set: { Prefs.upColor = $0; app.applySettings() })
            p.color("Download", get: { Prefs.downColor }, set: { Prefs.downColor = $0; app.applySettings() })
            let presets = Palette.tracePresets.map { preset in
                p.makeButton(preset.name) {
                    Prefs.setTraceColors(up: preset.up, down: preset.down)
                    app.applySettings()
                    NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
                }
            }
            p.buttons(presets, label: "Presets")

            p.header("Disk Lights")
            p.check("Show disk lights in the menu bar", get: { app.diskSettings.showDisks },
                    set: { app.diskSettings.showDisks = $0; app.applySettings() })
            p.popup("LED size", items: Prefs.sizeNames,
                    get: { app.diskSettings.ledSize }, set: { app.diskSettings.ledSize = $0; app.applySettings() })
            p.popup("Blink duration", items: DiskLightSettings.durations.map { "\($0) ms" },
                    get: { DiskLightSettings.durations.firstIndex(of: app.diskSettings.durationMs) ?? 2 },
                    set: { app.diskSettings.durationMs = DiskLightSettings.durations[$0]; app.applySettings() })
            p.divider()
            let t = DiskDrivesTable(monitor: app.disk, settings: app.diskSettings) { app.applySettings() }
            self.drivesTable = t
            p.custom(t.makeScrollView(), height: 150) { t.reload() }
            p.note("One light per drive you tick; USB flash drives and SD cards appear here when plugged in. Hover over a light for that drive's read and write chart, with its volumes and free space.")
        })

        // Weather
        list.append(Pane(title: "Weather", symbol: "cloud.sun") { p in
            let on: () -> Bool = { Prefs.showWeather }
            p.header("Menu Bar")
            p.check("Show the weather", get: on, set: { Prefs.showWeather = $0; app.applySettings(); p.refresh() })
            p.popup("Units", items: ["°F, mph, inches, miles", "°C, km/h, millimetres, kilometres"],
                    get: { Prefs.weatherUnits.rawValue }, set: { Prefs.weatherUnits = WeatherUnits(rawValue: $0) ?? .us; app.applySettings(); p.refresh() })
            p.label { app.weather.summary }
            p.note("A glyph and one number: the sky and the temperature. When the weather turns, the glyph shows the worst thing happening and the number becomes the one worth acting on: see What Takes Over the Tile below. The tile greys out after 20 minutes without a fresh reading.")

            p.header("Location")
            p.popup("Weather for", items: ["This Mac's location", "A place I type in", "My Tempest station"],
                    get: { Prefs.weatherFollowStation ? 2 : Prefs.weatherManual ? 1 : 0 },
                    set: { Prefs.weatherManual = $0 == 1; Prefs.weatherFollowStation = $0 == 2; app.applySettings(); p.refresh() })
            p.text("Place", placeholder: "ZIP code, town, or latitude, longitude",
                   get: { Prefs.weatherPlaceText }, set: { Prefs.weatherPlaceText = $0; app.applySettings(); p.refresh() },
                   visible: { Prefs.weatherManual })
            p.text("Station ID", placeholder: "the number in your station's page address, e.g. 12345", width: 260,
                   get: { Prefs.weatherTempestID }, set: { Prefs.weatherTempestID = $0; app.applySettings(); p.refresh() },
                   visible: { Prefs.weatherFollowStation })
            p.text("Access token", placeholder: "from tempestwx.com ▸ Settings ▸ Data Authorizations", width: 340,
                   get: { TempestToken.value }, set: { TempestToken.value = $0; app.applySettings(); p.refresh() },
                   visible: { Prefs.weatherFollowStation })
            p.label { on() && Prefs.weatherFollowStation ? app.weather.stationStatus : "" }
            p.label { on() && Prefs.weatherFollowStation ? app.weather.stationReadings : "" }
            p.label { on() ? app.weather.location.status : "" }
            p.note("This Mac's location: the weather where the Mac is. If a weather station is chosen below, its readings take over while its hub is on this network, and away from it you get the weather where you are. My Tempest station: your station's weather wherever the Mac is. At home it comes from the hub on your network, with no account. Away, BoostBar reads it from Tempest about once a minute, which needs the Station ID and an access token from your Tempest account (Tempest only gives a station's readings to its owner). The forecast, alerts and radar are then for the station's location. The token is kept in your Keychain.")
            p.note("BoostBar asks macOS for a location to the nearest kilometre, keeps only that, and sends it to the forecast source below and nowhere else. A place you type is looked up with Apple's geocoder.")

            p.header("Forecast")
            p.popup("Source", items: ["US National Weather Service (United States only)", "Open-Meteo (worldwide)"],
                    get: { Prefs.weatherProvider }, set: { Prefs.weatherProvider = $0; app.applySettings(); p.refresh() })
            p.text("Open-Meteo key", placeholder: "optional, from an Open-Meteo subscription",
                   get: { Prefs.weatherOpenMeteoKey }, set: { Prefs.weatherOpenMeteoKey = $0; app.applySettings() },
                   visible: { Prefs.weatherProvider == 1 })
            p.note("The Weather Service is public-domain data and needs no key. Open-Meteo covers the whole world and adds a minutes-until-rain countdown; without a key its free service is for non-commercial use only (see open-meteo.com/en/terms), and with a key from one of its subscriptions BoostBar uses your account instead. Severe-weather alerts come from US sources whichever you choose. RainViewer radar covers most of the world; NEXRAD radar covers the United States only.")

            p.header("Weather Station", visible: { !Prefs.weatherFollowStation })
            let kinds = StationKind.allCases
            p.popup("Station", items: kinds.map(\.title), get: { kinds.firstIndex(of: Prefs.weatherStation) ?? 0 },
                    set: { Prefs.weatherStation = kinds[$0]; app.applySettings(); p.refresh() })
            p.text("Address", placeholder: "the station's address on your network, e.g. 192.168.1.50", width: 340,
                   get: { Prefs.weatherStationHost }, set: { Prefs.weatherStationHost = $0; app.applySettings(); p.refresh() },
                   visible: { Prefs.weatherStation.needsHost })
            p.label { app.weather.stationStatus }
            p.label { app.weather.stationReadings }
            p.note("A station on your own network supplies what's happening right now: temperature, wind, rain and lightning (Tempest, or Ecowitt with its lightning sensor). The forecast, alerts and radar still come from the source above. If the station falls silent for three minutes the tile goes back to the forecast source. macOS asks once to let BoostBar find devices on your local network.")

            p.header("What Takes Over the Tile")
            p.check("Always show the temperature", get: { Prefs.weatherTempOnly },
                    set: { Prefs.weatherTempOnly = $0; app.applySettings(); p.refresh() })
            p.note("Otherwise the most urgent of these that is happening takes the tile, top first. Anything outranked shows as a dot on the glyph, and the hover panel lists it all.")
            for rung in WeatherRung.optional {
                p.check(rung.title, indent: true, get: { !Prefs.weatherRungsOff.contains(rung) },
                        set: { var off = Prefs.weatherRungsOff; if $0 { off.remove(rung) } else { off.insert(rung) }; Prefs.weatherRungsOff = off; app.applySettings() },
                        enabled: { !Prefs.weatherTempOnly || rung == .advisory })
            }
            p.fold("Thresholds")
            let metric: () -> Bool = { Prefs.weatherUnits == .metric }
            p.slider("Gusts from", min: 15, max: 80, get: { Prefs.weatherGust }, set: { Prefs.weatherGust = ($0 / 5).rounded() * 5; app.applySettings() },
                     value: { metric() ? String(format: "%.0f km/h", ($0 / 5).rounded() * 5 * 1.609) : String(format: "%.0f mph", ($0 / 5).rounded() * 5) })
            p.slider("Lightning within", min: 3, max: 25, get: { Prefs.weatherLightning }, set: { Prefs.weatherLightning = $0.rounded(); app.applySettings() },
                     value: { metric() ? String(format: "%.0f km", $0.rounded() * 1.609) : String(format: "%.0f mi", $0.rounded()) })
            p.slider("Rain chance from", min: 30, max: 95, get: { Prefs.weatherPop }, set: { Prefs.weatherPop = ($0 / 5).rounded() * 5; app.applySettings() },
                     value: { String(format: "%.0f%%", ($0 / 5).rounded() * 5) }, caption: "in the coming hour")
            p.check("Alternate an urgent reading with the temperature every few seconds", get: { Prefs.weatherCycle },
                    set: { Prefs.weatherCycle = $0; app.applySettings() })
            p.note("A reading takes the tile the moment it trips and lets go only after things have stayed calm for a while (30 minutes after the last lightning strike, 10 for wind and temperature, 5 for rain), so the tile never flickers at a threshold. Heavy rain is 0.3 inches (7.6 mm) an hour; dangerous temperatures are a heat index of 100 °F, a wind chill of 20 °F, or a freeze.")

            p.header("Hover Panel")
            p.check("Show the radar loop", get: { Prefs.weatherRadar }, set: { Prefs.weatherRadar = $0; p.refresh() })
            p.popup("Radar", items: WeatherRadar.Style.allCases.map(\.title),
                    get: { Prefs.weatherRadarStyle.rawValue }, set: { Prefs.weatherRadarStyle = WeatherRadar.Style(rawValue: $0) ?? .rainViewer },
                    enabled: { Prefs.weatherRadar })
            p.popup("Radar zoom", items: WeatherRadar.Span.allCases.map(\.title),
                    get: { Prefs.weatherRadarSpan.rawValue }, set: { Prefs.weatherRadarSpan = WeatherRadar.Span(rawValue: $0) ?? .auto },
                    enabled: { Prefs.weatherRadar })
            p.note("Hover over the tile for why it shows what it shows, wind, humidity, pressure and rain, the next 24 hours (temperature as a line, chance of rain as bars) and the last 50 minutes of radar around you. Radar is from RainViewer, or NEXRAD from the Iowa Environmental Mesonet, over an Apple Maps picture; it's only downloaded while the panel is open.")
        })

        // Alerts
        list.append(Pane(title: "Alerts", symbol: "bell.badge") { p in
            p.header("When an Alert Trips")
            p.check("Show a red badge in the menu bar until it clears", get: { Prefs.alertBadge }, set: { Prefs.alertBadge = $0; app.applySettings() })
            p.check("The eyes react (each alert has its own look)", get: { Prefs.alertEyes }, set: { Prefs.alertEyes = $0 })
            p.check("Send a notification (at most once every 15 minutes per alert)", get: { Prefs.alertNotify },
                    set: { v in app.setAlertNotify(v) { p.refresh() } })
            p.note("Eyes: angry at a busy CPU, alarmed by memory pressure or a full disk, sweating when hot, sad at a low battery, startled by a network spike. Hover over the badge, or open the menu, to see what tripped.")
            p.header("Alerts")
            func on(_ k: AlertKind) -> () -> Bool { { Prefs.alertOn(k) } }
            func setOn(_ k: AlertKind) -> (Bool) -> Void { { Prefs.setAlertOn(k, $0); p.refresh() } }
            p.check(AlertKind.cpu.title, get: on(.cpu), set: setOn(.cpu))
            p.slider("Above", min: 50, max: 100, get: { Prefs.alertThreshold(.cpu) },
                     set: { Prefs.setAlertThreshold(.cpu, ($0 / 5).rounded() * 5) }, value: { String(format: "%.0f%%", ($0 / 5).rounded() * 5) },
                     enabled: on(.cpu))
            let spans: [Double] = [10, 30, 60, 120, 300]
            p.popup("For", items: ["10 seconds", "30 seconds", "1 minute", "2 minutes", "5 minutes"],
                    get: { spans.firstIndex(of: Prefs.alertCPUSeconds) ?? 2 }, set: { Prefs.alertCPUSeconds = spans[$0] }, enabled: on(.cpu))
            p.divider()
            p.check(AlertKind.memory.title, get: on(.memory), set: setOn(.memory))
            p.popup("Level", items: ["Elevated or critical (yellow or red)", "Critical (red)"],
                    get: { Prefs.alertThreshold(.memory) < 0.5 ? 0 : 1 }, set: { Prefs.setAlertThreshold(.memory, Double($0)) }, enabled: on(.memory))
            #if !APPSTORE
            p.divider()
            p.check(AlertKind.heat.title, get: on(.heat), set: setOn(.heat))
            p.slider("At", min: 70, max: 110, get: { Prefs.alertThreshold(.heat) }, set: { Prefs.setAlertThreshold(.heat, $0.rounded()); app.applySettings() },
                     value: { AlertCenter.temperatureText($0.rounded()) }, caption: "CPU temperature", enabled: on(.heat))
            #endif
            p.divider()
            p.check(AlertKind.battery.title, get: on(.battery), set: setOn(.battery))
            p.slider("At or below", min: 5, max: 50, get: { Prefs.alertThreshold(.battery) }, set: { Prefs.setAlertThreshold(.battery, $0.rounded()) },
                     value: { String(format: "%.0f%%", $0.rounded()) }, caption: "on battery power", enabled: on(.battery))
            p.divider()
            p.check(AlertKind.disk.title, get: on(.disk), set: setOn(.disk))
            p.check("Also watch external drives", indent: true, get: { Prefs.alertExternalDisks }, set: { Prefs.alertExternalDisks = $0 }, enabled: on(.disk))
            p.slider("Free space", min: 2, max: 30, get: { Prefs.alertThreshold(.disk) }, set: { Prefs.setAlertThreshold(.disk, $0.rounded()) },
                     value: { String(format: "%.0f%%", $0.rounded()) }, caption: "or less", enabled: on(.disk))
            p.divider()
            p.check(AlertKind.network.title, get: on(.network), set: setOn(.network))
            let rates: [Double] = [1, 5, 10, 25, 50, 100, 250, 500, 1000]
            p.popup("Faster than", items: rates.map { $0 >= 1000 ? "1 GB/s" : String(format: "%.0f MB/s", $0) },
                    get: { rates.firstIndex(of: Prefs.alertThreshold(.network)) ?? 4 }, set: { Prefs.setAlertThreshold(.network, rates[$0]) },
                    enabled: on(.network))
        })

        // Eyes
        list.append(Pane(title: "Eyes", symbol: "eyes") { p in
            p.header("Googly Eyes")
            p.check("Show googly eyes that follow the mouse", get: { Prefs.showEyes }, set: { Prefs.showEyes = $0; app.applySettings() })
            p.popup("Size", items: Prefs.sizeNames, get: { Prefs.eyeSize }, set: { Prefs.eyeSize = $0; app.applySettings() })
            p.check("Single eye (cyclops)", get: { Prefs.singleEye }, set: { Prefs.singleEye = $0; app.applySettings() })
            p.header("Behavior")
            p.check("Googly wobble", get: { Prefs.googly }, set: { Prefs.googly = $0; app.applySettings() })
            p.check("Blink now and then", get: { Prefs.eyeBlink }, set: { Prefs.eyeBlink = $0; app.applySettings() })
            p.check("Allow cross-eyed (each eye follows the pointer on its own)", get: { Prefs.allowCrossEye },
                    set: { Prefs.allowCrossEye = $0; app.applySettings() },
                    enabled: { !Prefs.singleEye })
            p.check("Lazy (they take their time following the pointer)", get: { Prefs.lazyEyes }, set: { Prefs.lazyEyes = $0; app.applySettings() })
            p.header("Looks")
            p.check("Pirate eyepatch", get: { Prefs.pirate }, set: { Prefs.pirate = $0; app.applySettings() },
                    enabled: { !Prefs.singleEye })
            p.popup("Lashes", items: ["None", "Natural", "Fake"], get: { Prefs.lashes }, set: { Prefs.lashes = $0; app.applySettings() })
            p.popup("Santa hat", items: ["Auto (in December)", "On", "Off"], get: { Prefs.santaHat }, set: { Prefs.santaHat = $0; app.applySettings() })
            p.note("A fur brim across the top of the eyes and a pom hanging beside them. Move the pointer over the pom to bat it about.")
            p.note("On by default. While the eyes wear the Santa hat a click opens the Santa toy picks either way; with this off, a click opens the About window the rest of the year. Both pages are on macsboost.com.")
            p.header("Emotions")
            // one box, two columns: each mood is set off by something the Mac is doing (hover a name to see what)
            let all = Emotion.allCases
            var moodBoxes: [NSButton] = []
            for (i, e) in all.enumerated() {
                let b = HoverCheckbox(checkboxWithTitle: e.title, target: nil, action: nil)
                b.toolTip = e.when
                b.onHover = { on in app.previewEmotion(e, on) }       // hover a name to see the eyes do it
                b.widthAnchor.constraint(equalToConstant: 200).isActive = true
                b.target = p.actionBox { _ in
                    var off = Prefs.emotionsOff
                    if moodBoxes[i].state == .on { off.remove(e) } else { off.insert(e) }
                    Prefs.emotionsOff = off
                    app.applySettings()
                }
                b.action = #selector(ActionBox.run(_:))
                moodBoxes.append(b)
            }
            let half = (all.count + 1) / 2
            for k in 0..<half {
                var cells: [NSView] = [moodBoxes[k]]
                if k + half < all.count { cells.append(moodBoxes[k + half]) }
                p.addRow(p.row(cells))
            }
            p.addRow(NSView(), onRefresh: {
                let off = Prefs.emotionsOff
                for (i, e) in all.enumerated() { moodBoxes[i].state = off.contains(e) ? .off : .on; moodBoxes[i].isEnabled = Prefs.showEyes }
            })
            p.note("Sleepy when idle, alarmed or angry when the CPU is slammed, sweating when hot, happy on the charger, sad with no network, suspicious of a lingering pointer, a one-eye skeptical squint when you whip the pointer around, startled by a new drive, bored now and then, and hearts for a tip. Hover over a name to see the eyes do it (and when it shows).")
            p.footnote("Click the eyes to open MacsBoost's page in your browser (the Santa toy picks while they wear the Santa hat), or the About window when you're offline. Circle the pointer over them two and a half times to spin them. On a MacBook with a motion sensor, shake the Mac to make them dizzy. A tribute to the classic desktop toys that kept an eye on your cursor.")
        })

        // Holiday lights and snow (in both editions; only the tilt sensor is left out of the App Store one)
        list.append(Pane(title: "Lights", symbol: "lightbulb") { p in
            let lights = LightsController.shared
            func changed() { app.applySettings() }
            p.header("Holiday Lights")
            p.check("Hang holiday lights across the desktop (adds a light switch to the bar)", get: { LightPrefs.enabled }, set: { LightPrefs.enabled = $0; changed() })
            p.note("Clicks pass straight through the lights. Click the switch in the bar to work them.")
            p.check("In December, hang the lights without being asked", get: { LightPrefs.decemberAuto }, set: { LightPrefs.decemberAuto = $0; changed() })
            p.popup("Switch look", items: ["Toggle", "Decorator"], get: { LightPrefs.switchStyle }, set: { LightPrefs.switchStyle = $0; changed() })
            p.popup("Switch does", items: ["Turns the lights on and off", "Hangs the lights and takes them down"],
                    get: { LightPrefs.switchMode }, set: { LightPrefs.switchMode = $0; changed() })
            #if !APPSTORE
            // in step with the other machines of the ClipBridge group (LightsSync.swift): read every tick, so no restart
            p.check("Sync", get: { LightPrefs.sync }, set: { LightPrefs.sync = $0; changed(); p.refresh() })
            p.note {
                let what = "Same lights at the same moment on the machines in your ClipBridge group."
                return LightsSyncHost.shared.hasGroup ? what : what + " Needs ClipBridge and another machine in its group."
            }
            #endif
            p.header("Snow")
            p.check("Snow", get: { LightPrefs.snowOn }, set: { LightPrefs.snowOn = $0; changed() })
            p.popup("Amount", items: ["Light", "Medium", "Heavy", "Use the weather"],
                    get: { max(1, min(4, LightPrefs.snow)) - 1 }, set: { LightPrefs.snow = $0 + 1; changed() })
            p.note("Use the weather: it snows on the desktop when the weather gauge reports snow (light, medium or heavy by how fast it is falling; light for sleet), and stops when it stops. The weather gauge has to be on.")
            p.check("Give snow its own switch", get: { LightPrefs.snowOwnSwitch }, set: { LightPrefs.snowOwnSwitch = $0; changed() })
            p.note("Off: snow falls while the lights are on, and the light switch turns both off; untick Snow to keep the lights without it. On: the Snow tick is also a switch in the bar and the menu, and snow can fall without the lights.")
            p.check("The weather's wind blows the snow (needs the weather gauge on)", get: { LightPrefs.snowWind }, set: { LightPrefs.snowWind = $0; changed() })
            p.check("The pointer stirs the snow (near flakes more than far ones)", get: { LightPrefs.snowWisps }, set: { LightPrefs.snowWisps = $0; changed() })
            #if !APPSTORE
            if ShakeDetector.hasSensor {
                p.check("Tilting or shaking this MacBook moves the snow (it drifts downhill, and a shake throws it about)", get: { LightPrefs.snowTilt }, set: { LightPrefs.snowTilt = $0; changed() })
            }
            #endif
            p.check("Snow piles up along the bottom of the screen", get: { LightPrefs.snowPiles }, set: { LightPrefs.snowPiles = $0; changed() })
            p.header("Bulbs")
            p.popup("Bulbs", items: BulbType.allCases.map(\.title), get: { LightPrefs.type.rawValue }, set: { LightPrefs.type = BulbType(rawValue: $0) ?? .c9; changed(); p.refresh() },
                    trailing: p.makePopup(["Drip: Off", "Drip: Low", "Drip: Medium", "Drip: High"], get: { LightPrefs.dripSpeed }, set: { LightPrefs.dripSpeed = $0; changed() }, visible: { LightPrefs.type == .icicle }))
            p.popup("Style", items: ["Realistic", "8-bit retro"], get: { LightPrefs.retro ? 1 : 0 }, set: { LightPrefs.retro = $0 == 1; changed() })
            p.popup("Colors", items: LightPalette.allCases.map(\.title), get: { LightPalette.allCases.firstIndex(of: LightPrefs.palette) ?? 0 },
                    set: { LightPrefs.palette = LightPalette.allCases[$0]; changed() })
            p.check("Warm-white bulbs (a fourth, warm white light inside each bulb makes the white)", get: { LightPrefs.rgbw }, set: { LightPrefs.rgbw = $0; changed() })
            p.slider("Bulb glass", min: 0, max: 100, get: { LightPrefs.glass }, set: { LightPrefs.glass = $0; changed() },
                     value: { String(format: "%.0f%%", $0) }, caption: "Lower lets the desktop show through the bulbs.")
            p.slider("Transparency", min: 0, max: 90, get: { LightPrefs.transparency }, set: { LightPrefs.transparency = $0; changed() },
                     value: { String(format: "%.0f%%", $0) }, caption: "Fades the whole string, wire and glow included.")
            p.slider("Glow", min: 0, max: 100, get: { LightPrefs.glow }, set: { LightPrefs.glow = $0; changed() }, value: { String(format: "%.0f%%", $0) })
            p.slider("Bulb size", min: 60, max: 160, get: { LightPrefs.size }, set: { LightPrefs.size = $0; changed() }, value: { String(format: "%.0f%%", $0) })
            p.slider("Spacing", min: 60, max: 200, get: { LightPrefs.spacing }, set: { LightPrefs.spacing = $0; changed() }, value: { String(format: "%.0f%%", $0) })
            p.slider("Droop between hooks", min: 0, max: 30, get: { LightPrefs.swag }, set: { LightPrefs.swag = $0; changed() }, value: { String(format: "%.0f pt", $0) })
            p.slider("Filament glow", min: 0, max: 1, get: { LightPrefs.filament }, set: { LightPrefs.filament = $0; changed() },
                     value: { $0 < 0.01 ? "Off" : String(format: "%.2f s", $0) })
            p.note("How long a bulb glows on after it goes off, fading and reddening like a real filament; it lights a third as fast. LED bulbs and the LED tape switch at once.")
            p.popup("Screen edge", items: ["No lights on the screen edge", "Along the top of the screen", "Around the whole screen"],
                    get: { LightPrefs.edge }, set: { LightPrefs.edge = $0; changed(); p.refresh() },
                    trailing: p.makePopup(["Foreground", "Mid", "Background"], get: { LightPrefs.layer }, set: { LightPrefs.layer = $0; changed() }, visible: { LightPrefs.edge != 0 }))
            p.note("Foreground hangs the screen's string and the strings you hang yourself over everything. Mid hangs them behind app windows. Background hangs them on the desktop, behind the desktop's icons and widgets as well. Strings on app windows always hang on the window.")
            p.label { lights.layerStatus }
            p.check("Along the top of each app window too", get: { LightPrefs.onWindows }, set: { LightPrefs.onWindows = $0; changed() })
            p.label { lights.trackingStatus }
            p.check("The bulbs swing (dragging a window, the pointer brushing past)", get: { LightPrefs.physics }, set: { LightPrefs.physics = $0; changed(); p.refresh() })
            #if !APPSTORE
            if ShakeDetector.hasSensor {
                p.check("Tilting or swaying this MacBook moves them too", get: { LightPrefs.tilt }, set: { LightPrefs.tilt = $0; changed() })
            }
            #endif
            p.check("Hide the wires (only the bulbs poke in, flush with the edge)", get: { LightPrefs.flush }, set: { LightPrefs.flush = $0; changed() })
            p.button("Hang Your Own Strings…") { LightPrefs.enabled = true; changed(); LightStringEditor.shared.open() }
            p.button("Take Down My Strings") {
                guard !LightPrefs.strings.isEmpty else { return }
                let a = NSAlert()
                a.messageText = "Take down all the strings you hung?"
                a.informativeText = "This removes \(LightPrefs.strings.count == 1 ? "the string" : "all \(LightPrefs.strings.count) strings") you hung by hand. It can't be undone."
                a.addButton(withTitle: "Take Them Down")
                a.addButton(withTitle: "Cancel")
                guard a.runModal() == .alertFirstButtonReturn else { return }
                LightPrefs.strings = []; changed()
            }
            p.note("Drag across the screen to hang a string anywhere, then drag its ends to move them. Your strings show alongside the choice above.")
            p.header("What the Lights Show")
            p.popup("Driven by", items: LightSource.allCases.map(\.title), get: { LightPrefs.source.rawValue },
                    set: { LightPrefs.source = LightSource(rawValue: $0) ?? .pattern; changed(); p.refresh() })
            p.popup("Pattern", items: LightPattern.allCases.map(\.title), get: { LightPattern.allCases.firstIndex(of: LightPrefs.pattern) ?? 0 },
                    set: { LightPrefs.pattern = LightPattern.allCases[$0]; changed() })
            p.slider("Intensity", min: 10, max: 100, get: { LightPrefs.intensity }, set: { LightPrefs.intensity = $0; changed() }, value: { String(format: "%.0f%%", $0) })
            p.slider("Speed", min: 10, max: 100, get: { LightPrefs.speed }, set: { LightPrefs.speed = $0; changed() }, value: { String(format: "%.0f%%", $0) })
            p.popup("Gauge", items: ["Whatever the boost gauge reads"] + BoostMetric.allCases.map(\.title),
                    get: { LightPrefs.gaugeMetric + 1 }, set: { LightPrefs.gaugeMetric = $0 - 1; changed() }, enabled: { LightPrefs.source == .gauge })
            p.popup("Shown as", items: GaugeMode.allCases.map(\.title), get: { LightPrefs.gaugeMode.rawValue },
                    set: { LightPrefs.gaugeMode = GaugeMode(rawValue: $0) ?? .bargraph; changed() }, enabled: { LightPrefs.source == .gauge })
            p.fold("Advanced: Light Stream, DMX and OpenRGB")
            p.label { lights.addressLine }
            p.note("Light stream (Plummer-compatible): BoostBar listens the way a NightDriverStrip does, so NightDriverServer or any sender written for Dave Plummer's strips can drive the string. After five seconds without frames the pattern above takes over again.")
            p.text("Port", placeholder: "49152", width: 90, get: { String(LightPrefs.streamPort) },
                   set: { LightPrefs.streamPort = max(1, min(65535, Int($0.trimmingCharacters(in: .whitespaces)) ?? 49152)); changed() })
            p.check("Accept senders on the local network (off: this computer only)", get: { LightPrefs.streamLAN }, set: { LightPrefs.streamLAN = $0; changed() })
            p.check("Big-endian byte order (off: little-endian, what NightDriver senders use)", get: { LightPrefs.streamBigEndian },
                    set: { LightPrefs.streamBigEndian = $0; changed() })
            p.check("Stretch a stream with a different bulb count to fit the string", get: { LightPrefs.streamStretch }, set: { LightPrefs.streamStretch = $0; changed() })
            p.note("DMX over IP: Art-Net on UDP port 6454 and sACN (E1.31) on 5568. Three channels a bulb, red, green, blue, so 170 bulbs to a universe; the next universe carries on. Uses the local-network choice above.")
            p.text("First universe", placeholder: "lowest heard", width: 110, get: { LightPrefs.dmxUniverse < 0 ? "" : String(LightPrefs.dmxUniverse) },
                   set: { LightPrefs.dmxUniverse = Int($0.trimmingCharacters(in: .whitespaces)).map { max(0, min(63999, $0)) } ?? -1; changed() })
            p.check("Four channels a bulb (red, green, blue, white)", get: { LightPrefs.dmxRGBW }, set: { LightPrefs.dmxRGBW = $0; changed() })
            p.label { lights.streamStatus }
            p.note("OpenRGB: BoostBar can light the computer's own RGB hardware (keyboard, fans, strips, memory) with the same colours, through the free OpenRGB app. OpenRGB has to be running with its SDK server started.")
            p.check("Also light my RGB hardware through OpenRGB", get: { LightPrefs.openRGB }, set: { LightPrefs.openRGB = $0; changed() })
            p.text("OpenRGB address", placeholder: "127.0.0.1:6742", width: 160, get: { LightPrefs.openRGBAddress },
                   set: { let t = $0.trimmingCharacters(in: .whitespaces); LightPrefs.openRGBAddress = t.isEmpty ? "127.0.0.1:6742" : t; changed() })
            p.label { LightPrefs.openRGB ? lights.openRGB.status : "" }
            p.header("Windows")
            p.check("On every display", get: { LightPrefs.allDisplays }, set: { LightPrefs.allDisplays = $0; changed() })
            p.check("Leave the lights out of screenshots and screen sharing", get: { LightPrefs.hideFromCapture }, set: { LightPrefs.hideFromCapture = $0; changed() })
            p.check("Show over full-screen apps too", get: { LightPrefs.overFullScreen }, set: { LightPrefs.overFullScreen = $0; changed() })
            p.note("Patterns after Dave Plummer's NightDriverStrip LED effects (Dave's Garage).")
        })
        #if !APPSTORE
        // ClipBridge: copy on one machine, paste on another (see ClipBridge.swift). Every setting is here; none in the menu.
        list.append(Pane(title: "ClipBridge", symbol: "paperclip") { p in
            let cb = ClipBridgeHost.shared
            let on = { cb.running }
            p.header("ClipBridge")
            p.check("Enable ClipBridge", get: { ClipBridgeHost.enabled }, set: { cb.setEnabled($0); app.applySettings(); p.refresh() })
            p.note("Copy on one of your machines and paste on another: Macs, Windows PCs and Linux machines running ClipBridge. Copies go straight between your own machines, over your network or by Bluetooth, encrypted. No server carries them.", indent: true)
            p.check("Show the paperclip in the menu bar", indent: true, get: { ClipBridgeHost.showInBar },
                    set: { ClipBridgeHost.showInBar = $0; cb.apply() }, enabled: { ClipBridgeHost.enabled })
            p.label(indent: true) { cb.running ? "" : cb.statusText }
            // December 2026: Pair is the one thing to find here, so it sits in the top block, big and blue. No pause:
            // Enable ClipBridge is the on/off.
            p.prominentButton("Pair", symbol: "link", indent: true, enabled: { ClipBridgeHost.enabled }) { cb.addMachine() }
            p.note("Put the other machine next to this one and press Pair on both.", indent: true)

            p.header("Status", visible: on)
            p.label { cb.statusText }
            p.buttons([p.makeButton("Speed Test…") { cb.speedTest() }])

            p.header("Machines", visible: on)
            let rows = NSStackView()
            rows.orientation = .vertical
            rows.alignment = .leading
            rows.spacing = 6
            var shownKey = ""
            p.addRow(rows) {
                guard cb.machinesKey != shownKey else { return }
                shownKey = cb.machinesKey
                rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
                let list = cb.machines
                if list.isEmpty {
                    let t = NSTextField(labelWithString: cb.inGroup ? "No other machines in the group yet." : "No machines yet. Press Pair above.")
                    t.textColor = .secondaryLabelColor
                    rows.addArrangedSubview(t)
                }
                for m in list {
                    let l = NSTextField(labelWithString: m.line)
                    l.lineBreakMode = .byTruncatingTail
                    l.widthAnchor.constraint(equalToConstant: 420).isActive = true
                    let id = m.id
                    rows.addArrangedSubview(p.row([l, p.makeButton("Remove…") { cb.removeMember(id: id) }]))
                }
                if cb.inGroup { rows.addArrangedSubview(p.makeButton("Leave Group…") { cb.leaveGroup() }) }
            }

            p.header("Copying", visible: on)
            p.check("Send formatting with text", get: { !(cb.engine?.plainOnly ?? false) }, set: { cb.engine?.store.set("plain_only", !$0) })
            let keeps = [120, 300, 900]
            p.popup("Keep copies for", items: ["2 minutes (like Apple's own sync)", "5 minutes", "15 minutes"],
                    get: { keeps.firstIndex(of: Int(cb.engine?.keepSeconds ?? 120)) ?? 0 }, set: { cb.engine?.store.set("keep_time", keeps[$0]) })
            let notices = ["every", "slow", "off"]
            p.popup("Notice", items: ["Every copy and paste", "Only transfers over 1 second", "Off"],
                    get: { notices.firstIndex(of: cb.engine?.pasteNotice ?? "every") ?? 0 }, set: { cb.engine?.store.set("paste_notice", notices[$0]) })
            p.note("The paperclip rests white while another machine is linked by the network, and blue when the only links are Bluetooth. A copy from another machine turns it green while it's ready to paste, and for 2 minutes its hover shows the copy in the radar's place.")
            p.text("Name for Universal Clipboard copies", placeholder: "Mac's iPhone", width: 170,
                   get: { strv(cb.engine?.store.get("univ_name")) }, set: { cb.engine?.store.set("univ_name", $0.trimmingCharacters(in: .whitespaces)) })
            p.note("Apple's clipboard doesn't say which device a copy came from. With one other Apple device, type its name here and the hover shows it.", indent: true)
            p.check("Pass copies on to Apple's clipboard", get: { (cb.engine?.store.get("apple_pass") as? Bool) != false }, set: { cb.engine?.store.set("apple_pass", $0) })
            p.note("One Mac at a time hands copies from your other machines to Apple's Universal Clipboard, so an iPhone gets them without ClipBridge being open. Off: an iPhone gets them only through the ClipBridge app.", indent: true)

            p.header("Transfers", visible: on)
            p.check("Pop up a transfer's progress", get: { ClipBridgeHost.popUpTransfers }, set: { ClipBridgeHost.popUpTransfers = $0 })
            p.note("A transfer that takes more than a moment opens the paperclip's hover by itself, with a pie of its progress, its speed and the time left. It closes a couple of seconds after the transfer ends.", indent: true)
            p.check("Show transfer progress in the menu bar", get: { ClipBridgeHost.progressInBar }, set: { ClipBridgeHost.progressInBar = $0; cb.apply() })
            p.note("A small bar beside the paperclip, filling left to right, with the speed under it.", indent: true)

            p.header("Big Files", visible: on)
            p.check("No size limit for files sent when pasted", get: { cb.engine?.unlimitedFiles ?? false }, set: { cb.engine?.store.set("unlimited_files", $0) })
            p.note("Small copies travel as soon as you copy: text, a picture up to 32 MB, files up to 8 MB. Bigger pictures and files wait on this Mac until you paste them on another machine.")

            p.header("Connection", visible: on)
            p.check("Enable Bluetooth", get: { ClipBridgeHost.bluetooth }, set: { cb.setBluetooth($0); p.refresh() })
            p.note("Off: ClipBridge doesn't use Bluetooth at all, and copies go over the network only.", indent: true)
            let routes = ["auto", "network", "bluetooth"]
            p.popup("Send by", items: ["Fastest connection", "Network only", "Bluetooth only"],
                    get: { routes.firstIndex(of: cb.engine?.routeMode ?? "auto") ?? 0 }, set: { cb.engine?.store.set("route_mode", routes[$0]) })
            p.check("Reachable from other networks", get: { cb.engine?.reachableEnabled ?? true }, set: { cb.engine?.setReachable($0) })
            p.note("Asks your router to forward a port to this Mac, so your other machines can reach it from another network.")

            p.header("Troubleshooting", visible: on)
            p.buttons([p.makeButton("Show Log…") { cb.showLog() }, p.makeButton("Export Log…") { cb.exportLog() }])
            p.check("Show content in the log", get: { cb.engine?.showContent ?? false }, set: { cb.engine?.showContent = $0 })
            p.check("Watch only (log copies, send nothing)", get: { cb.engine?.watchOnly ?? false }, set: { cb.engine?.watchOnly = $0 })
            p.check("Bluetooth trace for 5 minutes", get: { cb.engine?.tracing ?? false }, set: { _ in cb.engine?.traceToggle() })
        })
        #endif
        // Screen saver (both editions: the App Store one connects to savers the person installed from the download)
        list.append(Pane(title: "Screen Saver", symbol: "airplane") { p in
            var current = BundledSaver.all[min(SettingsWindow.initialSaver, BundledSaver.all.count - 1)]
            var o: SaverOptions { SaverConfig.options(for: current.scene) }
            func change(_ f: (inout SaverOptions) -> Void) {
                var x = SaverConfig.options(for: current.scene); f(&x); SaverConfig.save(x, for: current.scene)
            }
            p.header(SaverPack.name)
            p.label { SaverPack.status }
            #if APPSTORE
            let connect = p.makeButton("Connect to Screen Savers…") { SaverFolder.connect { _ in p.refresh() } }
            let removePack = p.makeButton("Remove Screensavers from This Mac") { SaverPack.remove(); p.refresh() }
            var packButtons: [NSButton] = [connect, removePack]
            let getPack = p.makeButton("Get the Screen Savers") { NSWorkspace.shared.open(SaverPack.downloadPage) }
            if Edition.linkStyle == 0 { packButtons.insert(getPack, at: 0) }
            p.buttons(packButtons)
            p.addRow(NSView(), onRefresh: {
                getPack.title = SaverPack.isOutdated ? "Get the Newer Version" : "Get the Screen Savers"
                connect.title = SaverFolder.connected ? "Connect Again…" : "Connect to Screen Savers…"
                removePack.isEnabled = SaverPack.isPartlyInstalled
            })
            p.note("App Store apps aren't allowed to install screen savers, so they're a separate free download"
                   + (Edition.linkStyle < 2 ? " from \(Edition.fullVersionAddress)" : "")
                   + ". Double-click each screen saver in the download to install it, then click Connect and choose the Screen Savers folder it opens to. "
                   + "That lets BoostBar see them and pass them the settings below. Settings you make before connecting are kept and passed on when you connect.")
            #else
            let installPack = p.makeButton("Download & Install") { SaverPack.install(quiet: false) { _ in p.refresh() }; p.refresh() }
            let removePack = p.makeButton("Remove Screensavers from This Mac") { SaverPack.remove(); p.refresh() }
            p.buttons([installPack, removePack])
            p.addRow(NSView(), onRefresh: {
                installPack.title = SaverPack.isInstalled ? "Reinstall" : "Download & Install"
                installPack.isEnabled = !SaverPack.busy
                removePack.isEnabled = SaverPack.isPartlyInstalled && !SaverPack.busy
            })
            p.note("BoostBar's four screen savers come as one separate download, so the app stays small. Once installed they update themselves along with BoostBar.")
            #endif
            p.header("Screen Saver")
            p.popup("Screen saver", items: BundledSaver.all.map(\.name), get: { BundledSaver.all.firstIndex { $0.scene == current.scene } ?? 0 },
                    set: { current = BundledSaver.all[$0]; p.refresh() })
            p.label { current.about }
            p.buttons([
                p.makeButton("Preview") { SaverPreviewWindow.shared.show(current) },
                p.makeButton("Use in System Settings…") {
                    #if APPSTORE
                    current.use()
                    #else
                    current.install()
                    #endif
                    p.refresh()
                },
            ])
            p.label {
                #if APPSTORE
                if !SaverFolder.connected { return "Install the screen savers and connect above to preview and use it." }
                #endif
                return current.isInstalled ? "✓ Installed. To use it: System Settings ▸ Wallpaper ▸ Screen Saver, then pick it under Other (at the end)." : "Not installed yet. It comes with the screensaver pack above."
            }
            p.note("A hot corner can start the screen saver: Sleep & Scrolling ▸ Hot Corners.")

            // Watercraft Racing: who wins, how they celebrate, and how the race is covered
            let isRace = { current.scene == "jetrace" }, J = JetRaceChoices.self
            func choice(_ label: String, _ list: [JetRaceChoices.Choice], _ key: WritableKeyPath<SaverOptions, String?>) {
                p.popup(label, items: list.map(\.name), get: { J.index(list, o[keyPath: key]) }, set: { i in change { $0[keyPath: key] = list[i].id } })
            }
            p.header("Race", visible: isRace)
            choice("Winner", J.winners, \.winner)
            p.note("Random runs a fair race: any of the three can win. Pick a racer and every race is one that racer wins.")
            choice("Celebration", J.celebrations, \.celebration)
            p.note("After the finish the winner spins out, then celebrates. Random picks a different celebration each race.")
            choice("Water", J.waters, \.water)
            p.note("Mayhem is 12 ft surf breaking on the course: riders get thrown, swim back and climb on again.")
            choice("Santa hats", J.santas, \.santa)
            p.note("In December the riders wear Santa hats over their helmets. On keeps them on all year.")
            p.header("Coverage", visible: isRace)
            choice("Camera", J.cameras, \.camera)
            choice("Follow", J.follows, \.follow)
            p.check("Leaderboard", get: { o.board ?? true }, set: { v in change { $0.board = v } })
            p.check("Camera captions", get: { o.captions ?? false }, set: { v in change { $0.captions = v } })

            p.header("Flight", visible: { !isRace() })
            // the choice boxes are liveries (Flying Cars) or satellites (Starlink); Starships has none
            let maxChoices = BundledSaver.all.map(\.choices.count).max() ?? 0
            let boxes = (0..<maxChoices).map { _ in NSButton(checkboxWithTitle: "", target: nil, action: nil) }
            let choiceLabel = NSTextField(labelWithString: "")
            choiceLabel.widthAnchor.constraint(equalToConstant: 124).isActive = true
            for (i, b) in boxes.enumerated() {
                b.target = p.actionBox { _ in
                    let ids = current.choices.map(\.id)
                    guard i < ids.count else { return }
                    change { x in
                        var on = Set(x.liveries)
                        if boxes[i].state == .on { on.insert(ids[i]) } else { on.remove(ids[i]) }
                        if on.isEmpty { on.insert(ids[i]); boxes[i].state = .on }   // keep at least one
                        x.liveries = ids.filter(on.contains)
                    }
                }
                b.action = #selector(ActionBox.run(_:))
            }
            let choiceRow = p.row([choiceLabel] + boxes)
            p.addRow(choiceRow, onRefresh: {
                let ch = current.choices
                choiceRow.isHidden = ch.isEmpty
                choiceLabel.stringValue = current.scene == "starlink" ? "Satellites" : "Liveries"
                for (i, b) in boxes.enumerated() {
                    b.isHidden = i >= ch.count
                    if i < ch.count {
                        b.title = ch[i].name.replacingOccurrences(of: "Starlink ", with: "")
                        b.state = o.liveries.contains(ch[i].id) ? .on : .off
                    }
                }
            })
            let times: (Double) -> String = { String(format: "%.1f×", $0) }
            p.slider("How many", min: 1, max: 16, get: { Double(min(o.count, 16)) }, set: { v in change { $0.count = Int(v.rounded()) } },
                     value: { String(Int($0.rounded())) }, visible: { current.scene != "starlink" })
            p.slider("How many", min: 1, max: 69, get: { Double(o.count) }, set: { v in change { $0.count = Int(v.rounded()) } },
                     value: { String(Int($0.rounded())) }, caption: "up to 69 satellites",
                     visible: { current.scene == "starlink" })
            p.slider("Speed", min: 0.3, max: 3, get: { o.speed }, set: { v in change { $0.speed = v } }, value: times)
            p.slider("Flap speed", min: 0.2, max: 3, get: { o.flapSpeed }, set: { v in change { $0.flapSpeed = v } },
                     value: times, caption: "flaps, wings, fans, wheels")
            p.slider("Roll angle", min: -90, max: 90, get: { o.tilt ?? SaverConfig.defaultTilt(for: current.scene) },
                     set: { v in change { $0.tilt = (v / 2).rounded() * 2 } }, value: { String(format: "%.0f°", $0) },
                     caption: "how far each craft is rolled toward you",
                     trailing: p.makeButton("Default") { change { $0.tilt = nil }; p.refresh() })
            p.slider("Flock angle", min: 0, max: 360, get: { o.heading ?? SaverConfig.defaultHeading },
                     set: { v in change { $0.heading = v.rounded() } }, value: { SaverConfig.headingText($0) },
                     caption: "the direction they fly across the screen",
                     trailing: p.makeButton("Default") { change { $0.heading = nil }; p.refresh() })
            p.slider("Z-axis angle", min: -90, max: 90, get: { o.approach ?? 0 },
                     set: { v in change { let a = (v / 5).rounded() * 5; $0.approach = a == 0 ? nil : a } },
                     value: { SaverConfig.approachText($0) },
                     caption: "0° flies sideways; + toward you, − away from you",
                     trailing: p.makeButton("Default") { change { $0.approach = nil }; p.refresh() },
                     visible: { current.scene != "starlink" })
            p.check("Stunts (barrel rolls, veers, climbs and dives)", get: { o.stunts }, set: { v in change { $0.stunts = v } })

            p.header("Scene", visible: { !isRace() })
            p.slider("Oxidation", min: 0, max: 1, get: { o.oxidation }, set: { v in change { $0.oxidation = v } },
                     value: { String(format: "%.0f%%", $0 * 100) }, caption: "fresh tiles → after re-entry",
                     visible: { current.scene == "starships" })
            p.check("Crossing orbits (strings of satellites in an X pattern)", get: { o.crossing ?? true },
                    set: { v in change { $0.crossing = v } }, visible: { current.scene == "starlink" })
            p.check("Laser links between nearby satellites", get: { o.lasers ?? true },
                    set: { v in change { $0.lasers = v } }, visible: { current.scene == "starlink" })
            p.check("Roadster with Starman", get: { o.roadster ?? true },
                    set: { v in change { $0.roadster = v }; p.refresh() }, visible: { current.scene == "starships" })
            p.check("Stabilized (flies level with the ships instead of tumbling)", indent: true,
                    get: { o.roadsterStable ?? false }, set: { v in change { $0.roadsterStable = v } },
                    enabled: { o.roadster ?? true }, visible: { current.scene == "starships" })
            p.check("Close encounter", get: { o.closeEncounter ?? false },
                    set: { v in change { $0.closeEncounter = v } }, visible: { current.scene == "starships" })
            p.check("Santa hat on Starman all year (in December he wears one anyway)", indent: true,
                    get: { o.santa == "on" }, set: { v in change { $0.santa = v ? "on" : "auto" } },
                    enabled: { o.roadster ?? true }, visible: { current.scene == "starships" })
            p.check("Santa at the controls all year (in December he flies them anyway)",
                    get: { o.santa == "on" }, set: { v in change { $0.santa = v ? "on" : "auto" } }, visible: { current.scene == "cars" })
            p.check("Clouds (a blue daytime sky)", get: { o.clouds ?? false },
                    set: { v in change { $0.clouds = v }; p.refresh() }, visible: { current.scene == "cars" })
            p.check("Stars in the background", get: { o.stars }, set: { v in change { $0.stars = v } },
                    enabled: { !(current.scene == "cars" && (o.clouds ?? false)) })
            p.footnote("Changes apply the next time the screen saver starts, and in Preview. Not affiliated with SpaceX; the X1 SkyRacer, its liveries and the Starship come from the X1 SkyRacer Flying Car Race Sim.")
        })

        // Sleep & Scrolling: the things BoostBar does to the Mac (the App Store edition has no scroll reversing)
        list.append(Pane(title: SettingsWindow.sleepTab, symbol: "moon.zzz") { p in
            p.header("Keep Awake")
            p.check("Keep Mac Awake", get: { app.sleep.isPreventing }, set: { on in if on { app.sleep.prevent(for: nil) } else { app.endKeepAwake() } })
            let awake = { app.sleep.isPreventing }      // the rest go with it: greyed out while it's off
            p.label(indent: true) {
                if let u = app.sleep.until { return "Until \(DateFormatter.localizedString(from: u, dateStyle: .none, timeStyle: .short))" }
                return app.sleep.isPreventing ? "Until you turn it off" : ""
            }
            var forIndex = 2
            let start = p.makeButton("Start") { app.keepAwake(minutes: AppDelegate.awakeDurations[forIndex].minutes) }
            p.popup("Keep awake for", items: AppDelegate.awakeDurations.map(\.label),
                    get: { forIndex }, set: { forIndex = $0 }, trailing: start, enabled: awake)
            p.check("Keep the display on too", get: { app.sleep.keepDisplayAwake }, set: { app.setKeepDisplayAwake($0) }, enabled: awake)
            p.check("Keep Wi-Fi connected with the lid closed", get: { Prefs.keepWifiLidClosed }, set: { Prefs.keepWifiLidClosed = $0; app.sleep.reapply() }, enabled: awake)
            #if APPSTORE
            p.note("While Keep Awake is on and the Mac is on its power adapter, closing the lid doesn't put it to sleep, so Wi-Fi and downloads carry on. On battery, macOS still sleeps when the lid closes.", indent: true)
            #else
            p.note("While Keep Awake is on and the Mac is on its power adapter, closing the lid doesn't put it to sleep, so Wi-Fi and downloads carry on. On battery, macOS still sleeps when the lid closes; for that, use Stay awake with the lid closed below.", indent: true)
            #endif
            p.note("Keep Awake is also in the BoostBar menu for one-click access.")
            #if !APPSTORE
            p.divider()
            p.check("Stay awake with the lid closed", get: { app.lidSleepDisabled }, set: { _ in app.toggleLidSleep() }, enabled: awake)
            p.note("Runs “pmset -a disablesleep 1” (admin password). Turning off Keep Mac Awake ends this too. It stays on after quitting or restarting until you turn it off. Don’t bag a running Mac with this on.", indent: true)
            p.check("Toggle lid mode without a password", indent: true, get: { LidSleep.helperInstalled }, set: { _ in app.toggleLidHelper() }, enabled: awake)
            #endif
            p.header("Hot Corners")
            let corners = Corner.allCases.map(\.title)
            p.popup("Toggle Keep Awake", items: corners, get: { Prefs.cornerAwake.rawValue },
                    set: { Prefs.cornerAwake = Corner(rawValue: $0) ?? .none; app.applySettings() })
            #if !APPSTORE
            p.popup("Sleep now", items: corners, get: { Prefs.cornerSleep.rawValue },
                    set: { Prefs.cornerSleep = Corner(rawValue: $0) ?? .none; app.applySettings() })
            #endif
            p.popup("Start screen saver", items: corners, get: { Prefs.cornerSaver.rawValue },
                    set: { Prefs.cornerSaver = Corner(rawValue: $0) ?? .none; app.applySettings() })
            p.note("Rest the pointer in the corner for a moment; give each action its own corner. The screen saver that starts is the one chosen in System Settings. If macOS has its own Hot Corner there (System Settings ▸ Desktop & Dock ▸ Hot Corners), both will run.")
            #if !APPSTORE
            p.header("Mouse Scrolling")
            p.check("Reverse mouse scrolling", get: { Prefs.reverseScroll }, set: { app.setReverseScroll($0) })
            p.check("Include trackpad / Magic Mouse", indent: true, get: { Prefs.reverseTrackpad }, set: { app.setReverseTrackpad($0) })
            p.check("Include horizontal scrolling", indent: true, get: { Prefs.reverseHorizontal }, set: { app.setReverseHorizontal($0) })
            p.divider()
            p.label {
                ScrollReverser.hasPermission ? "✓ Accessibility permission granted"
                                             : "Needs Accessibility permission (Privacy & Security ▸ Accessibility)"
            }
            p.button("Show Me Where to Turn It On…") { PermissionGuide.shared.show() }
            #else
            p.divider()
            p.note("Not in the App Store edition: reverse scrolling, staying awake with the lid closed, and the Sleep Now corner. " + Edition.fullVersionHasThem)
            #endif
        })

        return list
    }
}
