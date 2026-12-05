import AppKit
import CoreGraphics

/// Turns phone messages into real mouse and keyboard events. Runs on its own queue so long typing never holds up the video.
enum Input {
    static let queue = DispatchQueue(label: "telehand.input", qos: .userInteractive)
    private static let src = CGEventSource(stateID: .hidSystemState)
    private static var held: Set<String> = []
    private static var lastDownTime: TimeInterval = 0
    private static var lastDownPos = CGPoint.zero
    private static var lastDownButton = ""
    private static var clickCount = 1
    private static var scrollRemX = 0.0, scrollRemY = 0.0
    /// Modifier keys the phone is holding down (a locked cmd, shift...). Added to every event until let go.
    private static var heldMods: CGEventFlags = []
    private static let modKeys: [String: (CGKeyCode, CGEventFlags)] = [
        "cmd": (55, .maskCommand), "shift": (56, .maskShift), "alt": (58, .maskAlternate), "opt": (58, .maskAlternate), "ctrl": (59, .maskControl),
    ]

    static func flags(_ mods: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in mods { if let k = modKeys[m] { f.insert(k.1) } }
        return f
    }

    /// Holds a modifier key down or lets it go, as a real key press, so things like the Cmd+Tab switcher stay open.
    static func setModifier(_ name: String, down: Bool) {
        guard let k = modKeys[name] else { return }
        if down { heldMods.insert(k.1) } else { heldMods.remove(k.1) }
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: k.0, keyDown: down) else { return }
        e.flags = heldMods
        send(e)
    }

    static var allowed: Bool { AXIsProcessTrusted() }

    /// When Telehand last posted an event of its own (system uptime).
    private static var lastPost: TimeInterval = 0

    /// Marks every event this app posts, so its own windows can tell them from a real hand
    /// (see StopWindow). The value itself means nothing.
    static let ownEventTag: Int64 = 0x54454C45   // "TELE"

    private static func send(_ e: CGEvent) {
        lastPost = ProcessInfo.processInfo.systemUptime
        e.setIntegerValueField(.eventSourceUserData, value: ownEventTag)
        e.post(tap: .cghidEventTap)
    }

    /// True when the real keyboard, mouse or trackpad was used in the last moment by someone at the
    /// Mac, as opposed to events Telehand posted itself. Call on Input.queue.
    static func personIsActive() -> Bool {
        guard let any = CGEventType(rawValue: UInt32.max) else { return false }   // "any input event"
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any)
        let sinceOurs = ProcessInfo.processInfo.systemUptime - lastPost
        return idle < 1.5 && idle < sinceOurs - 0.05
    }

    static func location() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    // MARK: Pointer

    static func move(to p: CGPoint, mods: CGEventFlags = []) {
        let from = location()
        let type: CGEventType
        let button: CGMouseButton
        if held.contains("left") { type = .leftMouseDragged; button = .left }
        else if held.contains("right") { type = .rightMouseDragged; button = .right }
        else if held.contains("middle") { type = .otherMouseDragged; button = .center }
        else { type = .mouseMoved; button = .left }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - from.x).rounded()))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - from.y).rounded()))
        if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount)) }
        e.flags = heldMods.union(mods)
        send(e)
    }

    static func moveBy(dx: Double, dy: Double, within bounds: CGRect, mods: CGEventFlags = []) {
        let now = location()
        var p = CGPoint(x: now.x + dx, y: now.y + dy)
        p.x = min(max(p.x, bounds.minX), bounds.maxX - 1)
        p.y = min(max(p.y, bounds.minY), bounds.maxY - 1)
        move(to: p, mods: mods)
    }

    static func button(_ name: String, down: Bool, count: Int? = nil, mods: CGEventFlags = []) {
        let p = location()
        let type: CGEventType
        let button: CGMouseButton
        switch name {
        case "right": type = down ? .rightMouseDown : .rightMouseUp; button = .right
        case "middle": type = down ? .otherMouseDown : .otherMouseUp; button = .center
        default: type = down ? .leftMouseDown : .leftMouseUp; button = .left
        }
        if down {
            let t = ProcessInfo.processInfo.systemUptime
            if let count {
                clickCount = count
            } else if name == lastDownButton, t - lastDownTime < 0.45,
                      abs(p.x - lastDownPos.x) < 6, abs(p.y - lastDownPos.y) < 6 {
                clickCount = min(clickCount + 1, 3)
            } else {
                clickCount = 1
            }
            lastDownTime = t; lastDownPos = p; lastDownButton = name
            held.insert(name)
        } else {
            held.remove(name)
        }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.flags = heldMods.union(mods)
        send(e)
    }

    static func click(_ name: String, count: Int?, mods: CGEventFlags = []) {
        if let count, count > 1 {
            for i in 1...min(count, 3) {
                button(name, down: true, count: i, mods: mods)
                usleep(12_000)
                button(name, down: false, mods: mods)
                usleep(12_000)
            }
        } else {
            button(name, down: true, count: count, mods: mods)
            usleep(12_000)
            button(name, down: false, mods: mods)
        }
    }

    /// Lets go of anything still pressed, for when a phone drops off mid-drag or with a modifier locked.
    static func releaseAll() {
        for b in held { button(b, down: false) }
        for name in ["cmd", "shift", "alt", "ctrl"] where heldMods.contains(modKeys[name]!.1) { setModifier(name, down: false) }
    }

    static func scroll(dx: Double, dy: Double, mods: CGEventFlags = []) {
        scrollRemX += dx; scrollRemY += dy
        let ix = Int32(scrollRemX.rounded(.towardZero)), iy = Int32(scrollRemY.rounded(.towardZero))
        guard ix != 0 || iy != 0 else { return }
        scrollRemX -= Double(ix); scrollRemY -= Double(iy)
        guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) else { return }
        e.flags = heldMods.union(mods)
        send(e)
    }

    // MARK: Keyboard

    /// Types text in any language by sending the characters themselves, so the Mac's keyboard layout does not matter.
    static func type(_ s: String) {
        for ch in s {
            if ch == "\n" || ch == "\r" || ch == "\r\n" { press(code: 36, flags: []); continue }
            if ch == "\t" { press(code: 48, flags: []); continue }
            let units = Array(String(ch).utf16)
            guard let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { continue }
            d.flags = []; u.flags = []
            d.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            u.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            send(d)
            send(u)
            usleep(2_000)
        }
    }

    private static func press(code: CGKeyCode, flags: CGEventFlags) {
        guard let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { return }
        d.flags = flags; u.flags = flags
        send(d)
        usleep(4_000)
        send(u)
        usleep(2_000)
    }

    private static let named: [String: CGKeyCode] = [
        "Enter": 36, "Return": 36, "Tab": 48, "Space": 49, " ": 49, "Backspace": 51, "Escape": 53, "Esc": 53,
        "Delete": 117, "Home": 115, "End": 119, "PageUp": 116, "PageDown": 121,
        "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
        "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98, "F8": 100,
        "F9": 101, "F10": 109, "F11": 103, "F12": 111,
    ]

    private static let chars: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
        "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// One key press with modifiers, for shortcuts and keys that are not text.
    static func key(_ name: String, mods: [String]) {
        var flags = Input.flags(mods).union(heldMods)
        var code: CGKeyCode?
        if let c = named[name] {
            code = c
            if name.hasPrefix("Arrow") { flags.insert([.maskNumericPad, .maskSecondaryFn]) }
            else if name.hasPrefix("F") && name.count > 1 || ["Home", "End", "PageUp", "PageDown", "Delete"].contains(name) {
                flags.insert(.maskSecondaryFn)
            }
        } else if name.count == 1, var ch = name.lowercased().first {
            if let base = shifted[ch] { ch = base; flags.insert(.maskShift) }
            else if name != name.lowercased() { flags.insert(.maskShift) }
            code = chars[ch]
        }
        if let code {
            press(code: code, flags: flags)
        } else if (mods.isEmpty || mods == ["shift"]) && heldMods.subtracting(.maskShift).isEmpty {
            type(name)   // a character with no key of its own on a US keyboard
        }
    }
}

/// Open apps and the clipboard. Call on the main thread.
enum Apps {
    private static var iconCache: [String: String] = [:]

    static func list() -> [[String: Any]] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { app in
                [
                    "pid": Int(app.processIdentifier),
                    "name": app.localizedName ?? "App",
                    "active": app.processIdentifier == front,
                    "icon": icon(app),
                ]
            }
    }

    private static func icon(_ app: NSRunningApplication) -> String {
        let key = app.bundleIdentifier ?? app.bundleURL?.path ?? "\(app.processIdentifier)"
        if let hit = iconCache[key] { return hit }
        var out = ""
        if let img = app.icon, let png = png(img, size: 96) {
            out = "data:image/png;base64," + png.base64EncodedString()
        }
        iconCache[key] = out
        return out
    }

    private static func png(_ img: NSImage, size: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    static func activate(pid: Int) {
        guard let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return }
        app.unhide()
        if let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        } else {
            app.activate()
        }
    }

    static func clipboard() -> String { NSPasteboard.general.string(forType: .string) ?? "" }

    static func setClipboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
