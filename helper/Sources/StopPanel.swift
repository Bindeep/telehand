import AppKit

/// A small "Stop Claude" button that floats on the Mac's own screen while Claude is working, for
/// the person sitting at the Mac. It can be dragged out of the way by its left edge and remembers
/// where it was put. Main thread only.
final class StopPanel: NSObject {
    static let shared = StopPanel()

    /// True while Claude is working or waiting for an answer. Read by the menu.
    private(set) var isShowing = false

    private var panel: StopWindow?
    private var button: NSButton?
    private let size = NSSize(width: 148, height: 34)
    private let originKey = "stopPanelOrigin"

    func setVisible(_ on: Bool) {
        isShowing = on
        if on {
            let p = panel ?? build()
            setTitle("Stop Claude")
            button?.isEnabled = true
            if !p.isVisible { place(p) }   // not again while it is up: that would snatch it back mid-drag
            p.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
        noteFrame()
    }

    // Where the button is, in the top-left-origin coordinates that clicks use. Read from other
    // queues (see covers), so it is kept behind a lock.
    private static let lock = NSLock()
    private static var covered: CGRect?

    /// True when a click at this point of the screen would land on the Stop button.
    static func covers(_ p: CGPoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return covered?.contains(p) ?? false
    }

    /// A display was added, removed or rearranged: the button's place on the screen may have changed.
    func screensChanged() { noteFrame() }

    private func noteFrame() {
        var r: CGRect?
        if let p = panel, p.isVisible, let primary = NSScreen.screens.first {
            let f = p.frame
            r = CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: f.height)
        }
        StopPanel.lock.lock(); StopPanel.covered = r; StopPanel.lock.unlock()
        // In a test copy, say where the button is, so a test can compare it with what the system reports.
        if Hub.trustsLocalPages, let r { log("the Stop button covers \(Int(r.minX)) \(Int(r.minY)) \(Int(r.width)) \(Int(r.height))") }
    }

    /// The same as pressing the button: used by the menu too.
    @objc func stop() {
        setTitle("Stopping…")
        button?.isEnabled = false
        netQ.async { AgentBridge.shared.stopFromMac() }
    }

    private func setTitle(_ text: String) {
        // The square is the usual sign for Stop; it is part of the words so the two stay together.
        let t = NSMutableAttributedString(string: "■  ", attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10, weight: .bold), .baselineOffset: 1])
        t.append(NSAttributedString(string: text, attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)]))
        button?.attributedTitle = t
        button?.setAccessibilityLabel(text)
    }

    private func build() -> StopWindow {
        let p = StopWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        // Not movable by its background: the system would then move it for any press-and-drag, the
        // helper's own included, without asking this app. DragBack below moves it instead.
        p.isMovableByWindowBackground = false
        p.isReleasedWhenClosed = false
        p.worksWhenModal = true   // Stop must still answer while one of this app's own alerts is open
        p.title = "\(Identity.name): Stop Claude"

        let back = DragBack(frame: NSRect(origin: .zero, size: size))
        back.material = .hudWindow
        back.blendingMode = .behindWindow
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = size.height / 2
        back.layer?.masksToBounds = true

        let grip = NSTextField(labelWithString: "⋮⋮")
        grip.font = .systemFont(ofSize: 13, weight: .semibold)
        grip.textColor = .secondaryLabelColor
        grip.frame = NSRect(x: 10, y: 8, width: 18, height: 18)
        grip.toolTip = "Drag to move"
        back.addSubview(grip)

        // Drawn by hand: a system button loses its colour in a window that is never the active one.
        let b = FirstClickButton(title: "", target: self, action: #selector(stop))
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor.systemRed.cgColor
        b.layer?.cornerRadius = 13
        b.frame = NSRect(x: 30, y: 4, width: size.width - 36, height: 26)
        b.toolTip = "Stops what Claude is doing on this Mac"
        back.addSubview(b)
        button = b
        setTitle("Stop Claude")

        p.contentView = back
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: p)
        panel = p
        return p
    }

    /// Where the person left it, if that spot is still on a screen; otherwise top centre of the main
    /// screen, just under the menu bar.
    private func place(_ p: NSWindow) {
        if let s = UserDefaults.standard.string(forKey: originKey) {
            let o = NSPointFromString(s)
            let frame = NSRect(origin: o, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) && $0.visibleFrame.contains(NSPoint(x: frame.midX, y: frame.midY)) }) {
                p.setFrameOrigin(o)
                return
            }
        }
        guard let v = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        p.setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.maxY - size.height - 6))
    }

    @objc private func moved() {
        guard let p = panel, p.isVisible else { return }
        UserDefaults.standard.set(NSStringFromPoint(p.frame.origin), forKey: originKey)
        noteFrame()
    }
}

/// The floating window. It never takes the keyboard, and it ignores clicks that this app posted
/// itself: only a real hand on the Mac's own mouse or trackpad can press Stop or move the button.
/// Claude's clicks, and taps relayed from a phone, fall on it without effect.
final class StopWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Input.ownEventTag { return }
        default: break
        }
        super.sendEvent(event)
    }
}

/// The pill behind the button. Pressing it anywhere outside the button and dragging moves the
/// window. Presses that the helper posted itself never get here: StopWindow drops them first.
final class DragBack: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// A button that acts on the first click even though its window is never the active one.
final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
