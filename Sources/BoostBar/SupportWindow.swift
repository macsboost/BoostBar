import AppKit
#if !APPSTORE
import WebKit
#endif

/// "About BoostBar" + energydrinkware support page.
/// In the menu any time, and shown once a few days after a fresh install.
///
/// Online, the window shows the About page from biz-cord.com (same design). It opens straight away with the
/// built-in page and swaps to the web page once that has loaded, so it never waits on the network; offline, or if
/// the page doesn't load in a few seconds, the built-in page stays. Neither page has anything about Amazon, not even
/// a button that leads there: Amazon doesn't allow that in installed software. The one big button on both is the
/// energy drink tip (a card payment through Stripe). Every link opens in the browser.
final class SupportWindow: NSObject, NSWindowDelegate {
    static let shared = SupportWindow()

    static let amount = "4.95"
    /// The About page shown in this window when online (the in-app copy, with nothing about Amazon in it).
    static let webAboutURL = "https://biz-cord.com/boostbar/app/about.html"
    /// Card payments via Stripe, hosted on biz-cord.com (that page decides which Stripe link to use).
    static let stripeURL = "https://biz-cord.com/boostbar/donate"

    private static let shownKey = "supportShownOnce"

    struct Link { let title: String; let url: String }
    static let sites: [Link] = [
        Link(title: "macsboost.com", url: "https://macsboost.com"),
        Link(title: "ssi-d.com", url: "https://ssi-d.com"),
        Link(title: "x1racing.com", url: "https://x1racing.com"),
        Link(title: "buildflyingcars.com", url: "https://buildflyingcars.com"),
        Link(title: "biz-cord.com", url: "https://biz-cord.com"),
    ]

    static let socials: [Link] = [
        Link(title: "@realx1racing", url: "https://x.com/realx1racing"),
        Link(title: "@macsboost", url: "https://x.com/macsboost"),
        Link(title: "@solarsi_d", url: "https://x.com/solarsi_d"),
    ]

    static let tmogURL = "https://tmog.org"

    private var window: NSWindow?
    /// The built-in page, kept so the window can go back to it when the Mac is offline.
    private var builtIn: NSView?
    private var builtInHeight: CGFloat = 0
#if !APPSTORE
    private var web: WKWebView?
    private var webShown = false
    private var webGiveUp: Timer?
#endif

    private var onClose: (() -> Void)?

    /// Not part of first run any more: the tip jar shows once, a few days after a fresh install, in turn with any
    /// other prompt. It is always in the menu ("Buy Mac an Energy Drink"). Called at launch and once a day.
    func showAfterAFewDays() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: Self.shownKey), let first = d.object(forKey: "firstLaunchDate") as? Date,
              Date().timeIntervalSince(first) > 4 * 86400 else { return }
        d.set(true, forKey: Self.shownKey)
        PromptQueue.add { done in
            self.onClose = done
            self.show()
        }
    }

    func windowWillClose(_ notification: Notification) {
        let f = onClose
        onClose = nil
        f?()
    }

    func show() {
        let w = window ?? makeWindow()
        window = w
#if !APPSTORE
        if Online.up { loadWebPage() } else if webShown { showBuiltIn() }
#endif
        NSApp.activate(ignoringOtherApps: true)
        if !w.isVisible { w.center() }
        w.makeKeyAndOrderFront(nil)
    }

    /// Layout check (`--snapshot-settings`): render the built-in About page to about.png.
    func snapshot(to dir: String) {
        let w = makeWindow()
        guard let v = w.contentView else { return }
        v.wantsLayer = true
        w.setFrameOrigin(NSPoint(x: -4000, y: -4000)); w.orderFrontRegardless()
        v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
        CATransaction.flush()
        let size = v.bounds.size, scale: CGFloat = 2
        guard let layer = v.layer, let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                                       bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(NSColor.windowBackgroundColor.cgColor); ctx.fill(CGRect(origin: .zero, size: size))
        layer.render(in: ctx)
        w.orderOut(nil)
        if let img = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("about.png"))
            print("about snapshot", Int(size.width), "x", Int(size.height))
        }
    }

    // MARK: Payment / link actions

    private static func open(_ s: String) {
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }

#if !APPSTORE
    @objc private func payStripe() {
        NotificationCenter.default.post(name: .boostBarTipClicked, object: nil)
        var c = URLComponents(string: Self.stripeURL)!
        c.queryItems = [
            .init(name: "amount", value: Self.amount),
            .init(name: "app", value: "BoostBar"),
            .init(name: "version", value: Updater.currentVersion),
        ]
        if let u = c.url { NSWorkspace.shared.open(u) }
    }

#endif

#if APPSTORE
    @objc private func tipAppStore() { Task { await TipJar.buy() } }
#endif

    @objc private func openSocial(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.socials.count else { return }
        Self.open(Self.socials[sender.tag].url)
    }

    @objc private func openSite(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.sites.count else { return }
        Self.open(Self.sites[sender.tag].url)
    }

    @objc private func openTMOG() { Self.open(Self.tmogURL) }

    /// The third-party notices shipped inside the app (falls back to the copy on GitHub).
    @objc private func openLicenses() {
        if let u = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt") { NSWorkspace.shared.open(u) }
        else { Self.open("https://github.com/macsboost/BoostBar/blob/main/THIRD-PARTY-NOTICES.txt") }
    }

    @objc private func closeWindow() { window?.close() }

#if !APPSTORE
    // MARK: The web About page

    private func loadWebPage() {
        guard !webShown, web == nil, var c = URLComponents(string: Self.webAboutURL) else { return }
        c.queryItems = [.init(name: "v", value: Updater.currentVersion), .init(name: "platform", value: "mac")]
        guard let url = c.url, let w = window else { return }
        let v = WKWebView(frame: NSRect(origin: .zero, size: w.contentLayoutRect.size), configuration: WKWebViewConfiguration())
        v.navigationDelegate = self
        v.uiDelegate = self
        v.allowsBackForwardNavigationGestures = false
        v.setValue(false, forKey: "drawsBackground")      // no white flash before the page paints
        web = v
        v.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 6))
        webGiveUp?.invalidate()
        webGiveUp = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in self?.dropWebPage() }
    }

    static func isAboutPage(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "biz-cord.com" || url.host == "www.biz-cord.com") && url.path.hasPrefix("/boostbar/app/about")
    }

    private func dropWebPage() {
        webGiveUp?.invalidate(); webGiveUp = nil
        guard !webShown else { return }
        web?.stopLoading(); web?.navigationDelegate = nil; web?.uiDelegate = nil
        web = nil
    }

    /// The page has loaded: swap it in, sized to the page (within the screen), keeping the window's top edge put.
    private func showWebPage(height: CGFloat) {
        guard let w = window, let v = web else { return }
        webGiveUp?.invalidate(); webGiveUp = nil
        webShown = true
        let maxH = (w.screen ?? NSScreen.main).map { $0.visibleFrame.height - 60 } ?? 800
        resize(w, toContentHeight: min(max(height, 300), maxH))
        v.alphaValue = 0
        w.contentView = v
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; v.animator().alphaValue = 1 }
    }

    private func showBuiltIn() {
        guard let w = window, let b = builtIn else { return }
        webShown = false
        web?.navigationDelegate = nil; web?.uiDelegate = nil; web = nil
        w.contentView = b
        resize(w, toContentHeight: builtInHeight)
    }

    private func resize(_ w: NSWindow, toContentHeight h: CGFloat) {
        var f = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w.contentLayoutRect.width, height: h))
        f.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - f.height)
        w.setFrame(f, display: true, animate: w.isVisible)
    }
#endif

    // MARK: Layout

    private func makeWindow() -> NSWindow {
        let width: CGFloat = 640
        let banner = Bundle.main.image(forResource: "SupportBanner")
        let bannerH: CGFloat = banner.map { width * $0.size.height / max($0.size.width, 1) } ?? 0
        #if APPSTORE
        let bodyH: CGFloat = 344
        #else
        let bodyH: CGFloat = 364        // the energy drink button is two lines tall
        #endif
        let size = NSSize(width: width, height: bannerH + bodyH)

        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "About BoostBar"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let content = NSView(frame: NSRect(origin: .zero, size: size))

        // Banner image across the top
        if let banner {
            let iv = NSImageView(frame: NSRect(x: 0, y: bodyH, width: width, height: bannerH))
            iv.image = banner
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.toolTip = "MacsBoost: Ultimate Energy"
            content.addSubview(iv)
        }

        var y = bodyH - 44
        let title = NSTextField(labelWithString: "BoostBar \(Updater.currentVersion) is energydrinkware ⚡")
        title.font = .systemFont(ofSize: 20, weight: .bold)
        title.alignment = .center
        title.frame = NSRect(x: 20, y: y, width: width - 40, height: 28)
        content.addSubview(title)

        y -= 44
        #if APPSTORE
        let blurbText = "It's free. If you like it, buy Mac an energy drink: it keeps the boost coming.\nBy Mac McAlpine · MacsBoost"
        #else
        let blurbText = "It's free. If you like it, buy Mac an energy drink: $\(Self.amount) keeps the boost coming.\nBy Mac McAlpine · MacsBoost"
        #endif
        let blurb = NSTextField(wrappingLabelWithString: blurbText)
        blurb.alignment = .center
        blurb.font = .systemFont(ofSize: 13)
        blurb.textColor = .secondaryLabelColor
        blurb.frame = NSRect(x: 40, y: y, width: width - 80, height: 40)
        content.addSubview(blurb)

        // Pay buttons
        y -= 56
#if APPSTORE
        let tip = NSButton(title: "Buy Mac an Energy Drink ⚡", target: self, action: #selector(tipAppStore))
        tip.bezelStyle = .rounded
        tip.controlSize = .large
        tip.bezelColor = .systemGreen
        tip.contentTintColor = .white
        tip.font = .systemFont(ofSize: 15, weight: .semibold)
        tip.frame = NSRect(x: (width - 320) / 2, y: y, width: 320, height: 40)
        content.addSubview(tip)
        Task { @MainActor in
            if let price = await TipJar.displayPrice() { tip.title = "Buy Mac an Energy Drink ⚡  \(price)" }
        }
        var x: CGFloat = 0

        y -= 26
        let hint = NSTextField(labelWithString: "Tips are handled securely by the App Store and don’t unlock anything. Just thanks.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        hint.frame = NSRect(x: 20, y: y, width: width - 40, height: 16)
        content.addSubview(hint)

#else
        // the big glowing energy drink button, like the one on the web page
        y -= 20
        let card = NSButton(title: "", target: self, action: #selector(payStripe))
        let green = NSColor(srgbRed: 0.45, green: 0.98, blue: 0.30, alpha: 1), ink = NSColor(srgbRed: 0.02, green: 0.13, blue: 0.04, alpha: 1)
        card.isBordered = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 16
        card.layer?.backgroundColor = green.cgColor
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
        card.layer?.borderWidth = 1
        card.layer?.masksToBounds = false
        card.layer?.shadowColor = green.cgColor
        card.layer?.shadowOpacity = 0.75
        card.layer?.shadowRadius = 10
        card.layer?.shadowOffset = .zero
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let words = NSMutableAttributedString(string: "⚡ Buy Mac an Energy Drink, Keep the Boost Coming!\n",
                                              attributes: [.font: NSFont.systemFont(ofSize: 15.5, weight: .heavy), .foregroundColor: ink, .paragraphStyle: para])
        words.append(NSAttributedString(string: "Stripe $\(Self.amount)",
                                        attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: ink.withAlphaComponent(0.85), .paragraphStyle: para]))
        card.attributedTitle = words
        (card.cell as? NSButtonCell)?.wraps = true
        card.setAccessibilityLabel("Buy Mac an Energy Drink, Keep the Boost Coming! Stripe $\(Self.amount)")
        card.toolTip = "Pay $\(Self.amount) by card (Stripe) on biz-cord.com"
        card.frame = NSRect(x: (width - 460) / 2, y: y, width: 460, height: 58)
        content.addSubview(card)
        var x: CGFloat = 0

        y -= 26
        let hint = NSTextField(labelWithString: "Card payments are processed by Stripe on biz-cord.com.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        hint.frame = NSRect(x: 20, y: y, width: width - 40, height: 16)
        content.addSubview(hint)

#endif
        // Site links
        y -= 40
        let linkFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        var linkButtons: [NSButton] = []
        for (i, site) in Self.sites.enumerated() {
            let b = NSButton(title: "", target: self, action: #selector(openSite(_:)))
            b.isBordered = false
            b.tag = i
            b.attributedTitle = NSAttributedString(string: site.title, attributes: [
                .font: linkFont, .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ])
            b.toolTip = site.url
            b.sizeToFit()
            linkButtons.append(b)
        }
        let totalW = linkButtons.reduce(0) { $0 + $1.frame.width } + CGFloat(linkButtons.count - 1) * 18
        x = (width - totalW) / 2
        for b in linkButtons {
            b.frame.origin = NSPoint(x: x, y: y)
            content.addSubview(b)
            x += b.frame.width + 18
        }

        // Follow on X
        y -= 26
        let follow = NSTextField(labelWithString: "Follow on 𝕏:")
        follow.font = .systemFont(ofSize: 12)
        follow.textColor = .secondaryLabelColor
        follow.sizeToFit()
        var socialButtons: [NSButton] = []
        for (i, s) in Self.socials.enumerated() {
            let b = NSButton(title: "", target: self, action: #selector(openSocial(_:)))
            b.isBordered = false
            b.tag = i
            b.attributedTitle = NSAttributedString(string: s.title, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ])
            b.toolTip = s.url
            b.sizeToFit()
            socialButtons.append(b)
        }
        let socialW = follow.frame.width + 10 + socialButtons.reduce(0) { $0 + $1.frame.width } + CGFloat(socialButtons.count - 1) * 16
        x = (width - socialW) / 2
        follow.frame.origin = NSPoint(x: x, y: y + 2)
        content.addSubview(follow)
        x += follow.frame.width + 10
        for b in socialButtons {
            b.frame.origin = NSPoint(x: x, y: y)
            content.addSubview(b)
            x += b.frame.width + 16
        }

        // Credit: HDD LED inspiration
        let credit = NSMutableAttributedString(string: "Thanks to Dave Plummer for the HDD LED inspiration. Check out ", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        credit.append(NSAttributedString(string: "TMOG (Task Manager OG)", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]))
        let creditButton = NSButton(title: "", target: self, action: #selector(openTMOG))
        creditButton.isBordered = false
        creditButton.attributedTitle = credit
        creditButton.toolTip = Self.tmogURL
        creditButton.sizeToFit()
        creditButton.frame.origin = NSPoint(x: (width - creditButton.frame.width) / 2, y: 60)
        content.addSubview(creditButton)

        // the holiday lights' light stream speaks the same protocol as Dave Plummer's NightDriverStrip
        let nd = NSTextField(labelWithString: "The holiday lights can play a light stream made for NightDriverStrip, Dave Plummer's open-source LED project.")
        nd.font = .systemFont(ofSize: 11)
        nd.textColor = .secondaryLabelColor
        nd.alignment = .center
        nd.frame = NSRect(x: 20, y: 80, width: width - 40, height: 15)
        content.addSubview(nd)

        let footer = NSTextField(labelWithString: "Free to use either way, may the boost be with you!")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.frame = NSRect(x: 20, y: 30, width: 380, height: 16)
        content.addSubview(footer)

        let licenses = NSButton(title: "", target: self, action: #selector(openLicenses))
        licenses.isBordered = false
        licenses.attributedTitle = NSAttributedString(string: "Licenses", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        licenses.toolTip = "BoostBar's licence and the third-party notices"
        licenses.sizeToFit()
        licenses.frame.origin = NSPoint(x: width - 20 - 90 - 14 - licenses.frame.width, y: 20)
        content.addSubview(licenses)

        let privacy = NSTextField(labelWithString:
            "BoostBar sends biz-cord.com one anonymous install count per version (no personal info). Turn it off in Settings ▸ General.")
        privacy.font = .systemFont(ofSize: 10)
        privacy.textColor = .tertiaryLabelColor
        privacy.frame = NSRect(x: 20, y: 12, width: 500, height: 14)
        privacy.lineBreakMode = .byTruncatingTail
        content.addSubview(privacy)

        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\u{1b}"
        close.frame = NSRect(x: width - 20 - 90, y: 14, width: 90, height: 32)
        content.addSubview(close)

        w.contentView = content
        builtIn = content
        builtInHeight = size.height
        return w
    }
}

#if !APPSTORE
extension SupportWindow: WKNavigationDelegate, WKUIDelegate {
    /// Only the About page itself loads in the window. Every link the page offers opens in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        // the page itself (the host may drop the ".html" with a redirect)
        if action.navigationType == .other, action.targetFrame?.isMainFrame == true, Self.isAboutPage(url) { return decisionHandler(.allow) }
        if action.targetFrame?.isMainFrame == false { return decisionHandler(.allow) }       // nothing on the page uses frames
        decisionHandler(.cancel)
        if ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
    }

    /// target="_blank" links: to the browser, never a new web view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }

    /// Anything but a 200 (a captive portal, a missing page) counts as no page: the built-in one stays.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let ok = (response.response as? HTTPURLResponse)?.statusCode == 200 && response.response.url.map(Self.isAboutPage) == true
        decisionHandler(ok ? .allow : .cancel)
        if !ok, webView === web { dropWebPage() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web, !webShown else { return }
        webView.evaluateJavaScript("document.documentElement.scrollHeight") { [weak self] h, _ in
            guard webView === self?.web else { return }
            self?.showWebPage(height: CGFloat((h as? NSNumber)?.doubleValue ?? 700))
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if webView === web { dropWebPage() } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if webView === web { dropWebPage() } }
}
#endif
