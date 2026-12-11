import AppKit
import CoreLocation

/// Prompts that would otherwise pile up at launch (the welcome, the Location Services prompt, the screen saver
/// pack offer, an update, the tip jar) wait their turn here, so only one is on screen at a time.
/// Each step gets a `done` to call when its window or alert has been answered.
enum PromptQueue {
    typealias Step = (_ done: @escaping () -> Void) -> Void
    private static var steps: [Step] = []
    private static var running = false

    static func add(_ step: @escaping Step) {
        steps.append(step)
        next()
    }

    private static func next() {
        guard !running, !steps.isEmpty else { return }
        running = true
        let step = steps.removeFirst()
        var finished = false
        step {
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                running = false
                next()
            }
        }
    }
}

/// The one short window a fresh install sees: what is in the bar and where Settings is.
/// The tip jar is no longer part of first run (it is in the menu, and shows once after a few days).
final class WelcomeWindow: NSObject, NSWindowDelegate {
    static let shared = WelcomeWindow()
    private var window: NSWindow?
    private var onClose: (() -> Void)?
    var openSettings: (() -> Void)?

    /// Call once at launch. Only a fresh install sees it.
    static func showIfFreshInstall() {
        guard Prefs.freshInstall else { return }
        PromptQueue.add { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { shared.show(then: done) }
        }
    }

    func show(then done: @escaping () -> Void) {
        onClose = done
        let w = window ?? makeWindow()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.center()
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let f = onClose
        onClose = nil
        f?()
    }

    @objc private func gotIt() { window?.close() }
    @objc private func settings() {
        window?.close()
        openSettings?()
    }

    private func makeWindow() -> NSWindow {
        let width: CGFloat = 460
        var lines = [
            "BoostBar now lives in your menu bar, at the top right of the screen.",
            "The bar shows your network, CPU, memory, battery and more. Point at any piece for a detailed chart.",
            "Click the bar to open its menu. Settings is in that menu, where you can turn each piece on or off.",
        ]
        if Prefs.showWeather, Prefs.weatherUsesMac, CLLocationManager().authorizationStatus == .notDetermined {
            lines.append("Next, macOS asks to use your location so the weather gauge shows local weather. "
                + "You can type a place in Settings instead.")
        }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)

        let title = NSTextField(labelWithString: "Welcome to BoostBar")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        stack.addArrangedSubview(title)
        for l in lines {
            let t = NSTextField(wrappingLabelWithString: l)
            t.font = .systemFont(ofSize: 13)
            t.preferredMaxLayoutWidth = width - 48
            stack.addArrangedSubview(t)
        }

        let ok = NSButton(title: "Got It", target: self, action: #selector(gotIt))
        ok.keyEquivalent = "\r"
        let s = NSButton(title: "Open Settings", target: self, action: #selector(settings))
        let buttons = NSStackView(views: [s, ok])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        stack.addArrangedSubview(buttons)
        stack.setCustomSpacing(18, after: stack.arrangedSubviews[stack.arrangedSubviews.count - 2])

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "Welcome to BoostBar"
        w.isReleasedWhenClosed = false
        w.delegate = self
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])
        w.contentView = content
        w.setContentSize(content.fittingSize)
        w.setAccessibilityLabel("Welcome to BoostBar")
        return w
    }
}
