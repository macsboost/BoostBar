import AppKit

/// "About BoostBar" + energydrinkware support page.
/// In the menu any time, and shown once a few days after a fresh install.
final class SupportWindow: NSObject, NSWindowDelegate {
    static let shared = SupportWindow()

    static let amount = "4.95"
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
        NSApp.activate(ignoringOtherApps: true)
        if !w.isVisible { w.center() }
        w.makeKeyAndOrderFront(nil)
    }

    /// Layout check (`--snapshot-settings`): render the About window to about.png. Drawn from its layers, so the
    /// glowing Amazon button shows.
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
    /// MacsBoost's Amazon page on macsboost.com. The links there carry MacsBoost's Amazon Associates tag; Amazon
    /// doesn't allow those links inside installed software, so the app opens the page and the page has the links.
    @objc private func shopAmazon() { NSWorkspace.shared.open(AppDelegate.shopPage) }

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

    // MARK: Layout

    private func makeWindow() -> NSWindow {
        let width: CGFloat = 640
        let banner = Bundle.main.image(forResource: "SupportBanner")
        let bannerH: CGFloat = banner.map { width * $0.size.height / max($0.size.width, 1) } ?? 0
        #if APPSTORE
        let bodyH: CGFloat = 344
        #else
        let bodyH: CGFloat = 384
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
        let blurbText = "It's free. Shop Amazon through MacsBoost and the boost keeps coming, at no extra cost to you.\nBy Mac McAlpine · MacsBoost"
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
        // the big glowing Amazon button (twice the size of the old pay buttons), with the card tip beside it
        y -= 32
        let shop = GlowButton(title: "🛒  Shop at Amazon", subtitle: "Same Amazon prices · keeps the boost coming ⚡",
                              target: self, action: #selector(shopAmazon))
        shop.toolTip = "Opens MacsBoost's Amazon page on macsboost.com"
        let shopW: CGFloat = 300, cardW: CGFloat = 140, gap: CGFloat = 16
        var x = (width - shopW - gap - cardW) / 2
        shop.frame = NSRect(x: x, y: y, width: shopW, height: 72)
        content.addSubview(shop)
        x += shopW + gap
        let card = NSButton(title: "Card  $\(Self.amount)", target: self, action: #selector(payStripe))
        card.bezelStyle = .rounded
        card.controlSize = .large
        card.bezelColor = NSColor(srgbRed: 0.39, green: 0.36, blue: 1.0, alpha: 1)
        card.contentTintColor = .white
        card.font = .systemFont(ofSize: 14, weight: .semibold)
        card.toolTip = "Buy Mac a $\(Self.amount) energy drink by card (Stripe) on biz-cord.com"
        card.frame = NSRect(x: x, y: y + 16, width: cardW, height: 40)
        content.addSubview(card)

        y -= 30
        let hint = NSTextField(labelWithString: "As an Amazon Associate, MacsBoost earns from qualifying purchases. Card tips go through Stripe on biz-cord.com.")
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
        return w
    }
}
