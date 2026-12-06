import AppKit
import CoreGraphics
import IOKit.pwr_mgt

struct DisplayInfo {
    let id: CGDirectDisplayID
    let bounds: CGRect      // screen points, global
    let pw: Int             // real pixels
    let ph: Int
    let main: Bool
    let name: String
}

enum Displays {
    private static let lock = NSLock()
    private static var names: [CGDirectDisplayID: String] = [:]

    /// Call on the main thread; NSScreen is the only place display names live.
    static func refreshNames() {
        var fresh: [CGDirectDisplayID: String] = [:]
        for s in NSScreen.screens {
            if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                fresh[CGDirectDisplayID(n.uint32Value)] = s.localizedName
            }
        }
        lock.lock(); names = fresh; lock.unlock()
    }

    static func all() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        lock.lock(); let known = names; lock.unlock()
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).enumerated().map { i, id in
            let b = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayInfo(id: id, bounds: b,
                               pw: mode?.pixelWidth ?? Int(b.width), ph: mode?.pixelHeight ?? Int(b.height),
                               main: id == mainID, name: known[id] ?? "Display \(i + 1)")
        }
    }
}

/// Keeps the Mac reachable: no idle sleep while the helper runs, screen on while a phone is connected.
enum Power {
    private static var systemID: IOPMAssertionID = 0
    private static var displayID: IOPMAssertionID = 0

    static func keepSystemAwake() {
        guard systemID == 0 else { return }
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "\(Identity.name) is waiting for your phone" as CFString, &systemID)
    }

    static func keepDisplayOn(_ on: Bool) {
        if on, displayID == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "A phone is controlling this Mac" as CFString, &displayID)
        } else if !on, displayID != 0 {
            IOPMAssertionRelease(displayID)
            displayID = 0
        }
    }

    static func wakeDisplay() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("\(Identity.name) phone connected" as CFString, kIOPMUserActiveLocal, &id)
    }
}

enum Codec: String { case h264, jpeg }

final class Client {
    let conn: Connection
    var codec: Codec?
    var sharp = false
    var preview = false   // a small, light picture for watching inside Chat
    var fps = 30
    var waitingForKey = true
    var needsRefresh = false
    var lastSeen = ProcessInfo.processInfo.systemUptime
    /// The page runs in a browser on this Mac itself, where Claude could be the one clicking.
    let onThisMac: Bool
    /// In words, how that was decided. Shown on the page when it is held to watching.
    let why: String
    /// Such a page may watch and chat, but not work the mouse and keyboard, set the clipboard,
    /// switch apps or tap Allow: all of those would let Claude approve or do things for itself.
    /// A copy started by hand with --print-code is a test copy, and trusts its own Mac.
    var limited: Bool { onThisMac && !Hub.trustsLocalPages }

    init(_ conn: Connection, onThisMac: Bool, why: String) { self.conn = conn; self.onThisMac = onThisMac; self.why = why }

    func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
        conn.sendText(s)
    }
}

/// Connects phones to the screen film and to the mouse and keyboard. Lives on netQ.
final class Hub {
    static let shared = Hub()
    static let trustsLocalPages = CommandLine.arguments.contains("--print-code") && !Identity.startedAtLogin

    private var clients: [ObjectIdentifier: Client] = [:]
    private var displayID = CGMainDisplayID()
    private var currentCfg: CaptureConfig?
    private var h264Msg: [String: Any]?
    private var jpegMsg: [String: Any]?
    private var timer: DispatchSourceTimer?
    private var tick = 0
    private var lastCursor = CGPoint(x: -1, y: -1)
    private var lastPerm: (screen: Bool, input: Bool)?
    private var lastKeyRequest = 0.0
    private var lastPermNote = 0.0
    private var captureFailures = 0
    private var askedForInput = false
    private var askedForScreen = false
    /// The phone that last pressed and may still be holding a button or modifier key.
    private var holder: ObjectIdentifier?
    let macName = Host.current().localizedName ?? "Mac"

    /// Called with the number of connected phones whenever it changes.
    var onClientsChanged: ((Int) -> Void)?

    // MARK: Phones coming and going

    func attach(_ conn: Connection, server: Server, onThisMac: Bool, why: String) {
        let client = Client(conn, onThisMac: onThisMac, why: why)
        let id = ObjectIdentifier(conn)
        clients[id] = client
        // A phone in the middle of sending a long voice recording is alive, even though no whole message has arrived yet.
        conn.onBytes = { [weak client] in client?.lastSeen = ProcessInfo.processInfo.systemUptime }
        conn.onText = { [weak self, weak client] text in
            guard let self, let client else { return }
            self.handle(client, text)
        }
        server.adopt(conn) { [weak self] in self?.detach(id) }
        Power.wakeDisplay()
        Power.keepDisplayOn(true)
        client.send(hello())
        if client.limited { client.send(["t": "local", "why": client.why]) }   // tells the page why control and Allow do nothing there
        startTimer()
        onClientsChanged?(clients.count)
        log("phone connected (\(clients.count) now)")
    }

    private func detach(_ id: ObjectIdentifier) {
        guard clients.removeValue(forKey: id) != nil else { return }
        // Only let go of what this phone was holding; an old dead link must not drop a newer one's drag.
        if holder == id || (clients.isEmpty && !AgentBridge.shared.isBusy) {   // never drop a drag Claude is in the middle of
            holder = nil
            Input.queue.async { Input.releaseAll() }
        }
        reconfigure()
        if clients.isEmpty {
            timer?.cancel(); timer = nil
            if !AgentBridge.shared.isBusy { Power.keepDisplayOn(false) }   // Claude still needs the screen
        }
        onClientsChanged?(clients.count)
        log("phone disconnected (\(clients.count) left)")
    }

    private func currentDisplay() -> DisplayInfo? {
        let all = Displays.all()
        if let d = all.first(where: { $0.id == displayID }) { return d }
        let d = all.first(where: { $0.main }) ?? all.first
        if let d { displayID = d.id }
        return d
    }

    private func permState() -> (screen: Bool, input: Bool) {
        (CGPreflightScreenCaptureAccess(), Input.allowed)
    }

    private func hello() -> [String: Any] {
        let all = Displays.all()
        let d = currentDisplay()
        let p = permState()
        lastPerm = p
        return [
            "t": "hello",
            "name": macName,
            "display": d.map { ["id": Int($0.id), "w": Int($0.bounds.width), "h": Int($0.bounds.height), "pw": $0.pw, "ph": $0.ph] } ?? [:],
            "displays": all.map { ["id": Int($0.id), "name": $0.name, "w": Int($0.bounds.width), "h": Int($0.bounds.height), "main": $0.main] },
            "perm": ["screen": p.screen, "input": p.input],
            "voice": Voice.info(),
        ]
    }

    private func broadcast(_ obj: [String: Any]) {
        for c in clients.values { c.send(obj) }
    }

    /// Cuts every phone off at once, for "Forget paired phones".
    func disconnectAll() {
        for c in Array(clients.values) { c.conn.close() }
    }

    // MARK: Video

    private func reconfigure() {
        let watching = clients.values.filter { $0.codec != nil }
        guard !watching.isEmpty, let d = currentDisplay() else {
            if currentCfg != nil {
                currentCfg = nil; h264Msg = nil; jpegMsg = nil
                CaptureManager.shared.set(nil)
            }
            return
        }
        let h264 = watching.contains { $0.codec == .h264 }
        let jpeg = watching.contains { $0.codec == .jpeg }
        let sharp = watching.contains { $0.sharp }
        // Preview only when everyone watching asked for it: a seventh of the data, so the Mac's upload
        // stays free for Claude's own traffic.
        let preview = !sharp && watching.allSatisfy { $0.preview }
        var w = sharp ? Double(d.pw) : Double(d.bounds.width)
        var h = sharp ? Double(d.ph) : Double(d.bounds.height)
        let cap = sharp ? 3840.0 : preview ? 960.0 : 1920.0
        if w > cap { h = h * cap / w; w = cap }
        let width = Int(w / 2) * 2, height = Int(h / 2) * 2
        let wanted = watching.filter { $0.codec == .h264 }.map { $0.fps }.max() ?? 12
        // Without a video-capable watcher, preview is whole pictures: keep those to 4 a second.
        let fps = preview ? (h264 ? min(10, max(5, wanted)) : 4) : h264 ? min(60, max(5, wanted)) : 12
        let cfg = CaptureConfig(displayID: d.id, width: width, height: height, fps: fps,
                                bitrate: sharp ? 8_000_000 : preview ? 500_000 : 3_500_000, h264: h264, jpeg: jpeg)
        if cfg != currentCfg {
            currentCfg = cfg; h264Msg = nil; jpegMsg = nil
            for c in watching { c.waitingForKey = true }
            CaptureManager.shared.set(cfg)
        }
    }

    func captureStarted(_ cfg: CaptureConfig) {
        netQ.async {
            guard cfg == self.currentCfg else { return }
            self.captureFailures = 0
            if cfg.jpeg {
                let msg: [String: Any] = ["t": "video", "codec": "jpeg", "w": cfg.width, "h": cfg.height]
                self.jpegMsg = msg
                for c in self.clients.values where c.codec == .jpeg { c.send(msg) }
            }
        }
    }

    func h264Config(codec: String, desc: Data, width: Int, height: Int) {
        netQ.async {
            guard let cfg = self.currentCfg, cfg.width == width, cfg.height == height else { return }
            let msg: [String: Any] = ["t": "video", "codec": codec, "w": width, "h": height, "desc": desc.base64EncodedString()]
            self.h264Msg = msg
            for c in self.clients.values where c.codec == .h264 {
                c.waitingForKey = true
                c.send(msg)
            }
        }
    }

    func captureFailed(_ why: String) {
        netQ.async {
            self.currentCfg = nil; self.h264Msg = nil; self.jpegMsg = nil
            let p = self.permState()
            self.lastPerm = p
            self.broadcast(["t": "perm", "screen": p.screen, "input": p.input])
            // Without the permission there is nothing to retry; the phone shows which switch to turn on.
            guard p.screen else { return }
            self.broadcast(["t": "error", "msg": "The Mac could not film its screen: \(why)"])
            self.captureFailures += 1
            // Keep trying, more slowly each time, for as long as a phone is watching.
            let wait = min(Double(self.captureFailures) * 2, 15)
            netQ.asyncAfter(deadline: .now() + wait) { if self.currentCfg == nil { self.reconfigure() } }
        }
    }

    /// One encoded picture from the capture side. kind: 1 H.264 key, 2 H.264 delta, 3 JPEG.
    func deliver(kind: UInt8, _ data: Data) {
        netQ.async {
            for c in self.clients.values {
                if kind == 3 {
                    guard c.codec == .jpeg else { continue }
                    if c.conn.pendingBytes > 400_000 { c.needsRefresh = true; continue }
                    c.conn.sendBinary(kind: 3, data)
                } else {
                    guard c.codec == .h264 else { continue }
                    let key = kind == 1
                    if c.waitingForKey && !key { continue }
                    if c.conn.pendingBytes > 1_500_000 { c.waitingForKey = true; continue }   // phone is behind: skip ahead
                    c.waitingForKey = false
                    c.conn.sendBinary(kind: kind, data)
                }
            }
        }
    }

    private func requestKey() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastKeyRequest > 0.5 else { return }
        lastKeyRequest = now
        CaptureManager.shared.requestKey()
    }

    // MARK: Timer: pointer position, catching up, permission changes

    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: netQ)
        t.schedule(deadline: .now() + 0.033, repeating: 0.033)
        t.setEventHandler { [weak self] in self?.onTick() }
        t.resume()
        timer = t
    }

    private func onTick() {
        tick += 1
        if let d = currentDisplay() {
            let p = Input.location()
            if p != lastCursor {
                lastCursor = p
                let x = min(max((p.x - d.bounds.minX) / d.bounds.width, 0), 1)
                let y = min(max((p.y - d.bounds.minY) / d.bounds.height, 0), 1)
                broadcast(["t": "cursor", "x": (x * 10000).rounded() / 10000, "y": (y * 10000).rounded() / 10000])
            }
        }
        // A phone that fell behind gets a fresh full picture once its queue has drained.
        if h264Msg != nil || jpegMsg != nil {
            for c in clients.values {
                if c.codec == .h264, c.waitingForKey, c.conn.pendingBytes < 200_000 { requestKey() }
                if c.codec == .jpeg, c.needsRefresh, c.conn.pendingBytes < 100_000 { c.needsRefresh = false; requestKey() }
            }
        }
        if tick % 30 == 0 {
            // The phone pings every 2 seconds. One that has been silent for 12 is gone (asleep, out of
            // range), so drop it; that also lets go of anything it was holding.
            let now = ProcessInfo.processInfo.systemUptime
            for c in Array(clients.values) where now - c.lastSeen > 12 {
                log("phone went silent, dropping it")
                c.conn.close()
            }
        }
        if tick % 45 == 0 {
            let p = permState()
            if let last = lastPerm, last.screen != p.screen || last.input != p.input {
                broadcast(["t": "perm", "screen": p.screen, "input": p.input])
                if p.screen, !last.screen { reconfigure() }
            }
            lastPerm = p
        }
    }

    // MARK: Messages from the phone

    /// A number from the phone, kept inside a sane range so no conversion to an integer can overflow.
    private func num(_ v: Any?) -> Double? {
        guard let d = (v as? NSNumber)?.doubleValue, d.isFinite else { return nil }
        return min(max(d, -1_000_000), 1_000_000)
    }

    private func point(_ msg: [String: Any], _ d: DisplayInfo) -> CGPoint? {
        guard let x = num(msg["x"]), let y = num(msg["y"]) else { return nil }
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        return CGPoint(x: d.bounds.minX + cx * (d.bounds.width - 1), y: d.bounds.minY + cy * (d.bounds.height - 1))
    }

    private func needInput(_ client: Client) -> Bool {
        if Input.allowed { return true }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPermNote > 2 {
            lastPermNote = now
            let p = permState()
            client.send(["t": "perm", "screen": p.screen, "input": p.input])
        }
        if !askedForInput {
            askedForInput = true
            DispatchQueue.main.async {
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
        }
        return false
    }

    private func handle(_ client: Client, _ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = msg["t"] as? String else { return }
        client.lastSeen = ProcessInfo.processInfo.systemUptime
        let id = ObjectIdentifier(client.conn)

        switch t {
        case "ping":
            client.send(["t": "pong", "n": msg["n"] ?? 0])

        case "start":
            client.codec = Codec(rawValue: msg["codec"] as? String ?? "") ?? .jpeg
            client.sharp = client.codec == .h264 && (msg["quality"] as? String) == "sharp"
            client.preview = (msg["quality"] as? String) == "preview"
            client.fps = Int(num(msg["fps"]) ?? 30)
            client.waitingForKey = true
            Power.wakeDisplay()
            if !CGPreflightScreenCaptureAccess() {
                let p = permState()
                client.send(["t": "perm", "screen": p.screen, "input": p.input])
                if !askedForScreen {
                    askedForScreen = true
                    DispatchQueue.main.async { _ = CGRequestScreenCaptureAccess() }
                }
            }
            captureFailures = 0
            let before = currentCfg
            reconfigure()
            if before != nil, before == currentCfg {
                // Already filming with these settings: hand over what a newcomer needs.
                if client.codec == .h264, let m = h264Msg { client.send(m) }
                if client.codec == .jpeg, let m = jpegMsg { client.send(m) }
                lastKeyRequest = 0
                requestKey()
            }

        case "stop":
            client.codec = nil
            if holder == id { holder = nil; Input.queue.async { Input.releaseAll() } }
            reconfigure()

        case "keyframe":
            client.waitingForKey = true
            requestKey()

        case "display":
            if let want = num(msg["id"]), want >= 0, Displays.all().contains(where: { Int($0.id) == Int(want) }) {
                displayID = CGDirectDisplayID(want)
                lastCursor = CGPoint(x: -1, y: -1)
                broadcast(hello())
                reconfigure()
            }

        case "move", "moveBy", "down", "up", "click", "scroll", "text", "key", "mod":
            guard !client.limited else { return }
            guard needInput(client), let d = currentDisplay() else { return }
            if t == "down" || (t == "mod" && (msg["down"] as? Bool) == true) { holder = id }
            performInput(t, msg, d)

        case "ai":
            AgentBridge.shared.handle(msg, from: client)

        case "voice":
            // A spoken instruction: the recording comes up as base64, the text goes back.
            let vid = (msg["id"] as? String).map { String($0.prefix(40)) } ?? ""
            guard let b64 = msg["data"] as? String, b64.count <= 3_600_000, let audio = Data(base64Encoded: b64), audio.count > 200 else {
                client.send(["t": "voiceText", "id": vid, "error": "That recording was empty or too long."]); return
            }
            let mime = msg["mime"] as? String ?? "audio/mp4"
            let lang = msg["lang"] as? String ?? "en-US"
            Voice.transcribe(audio, mime: String(mime.prefix(60)), lang: String(lang.prefix(12)), stillWanted: { [weak client] in client.map { !$0.conn.closed } ?? false }) { text, error in
                netQ.async {
                    if let text { client.send(["t": "voiceText", "id": vid, "text": text]) }
                    else { client.send(["t": "voiceText", "id": vid, "error": error ?? "The Mac could not understand that recording."]) }
                }
            }

        case "apps":
            sendApps(to: client, after: 0)

        case "activate":
            guard !client.limited else { return }
            if let pid = num(msg["pid"]) {
                DispatchQueue.main.async { Apps.activate(pid: Int(pid)) }
                sendApps(to: client, after: 0.5)
            }

        case "clipGet":
            DispatchQueue.main.async {
                let s = Apps.clipboard()
                netQ.async { client.send(["t": "clip", "s": String(s.prefix(200_000))]) }
            }

        case "clipSet":
            guard !client.limited else { return }
            if let s = msg["s"] as? String { DispatchQueue.main.async { Apps.setClipboard(s) } }

        default:
            break
        }
    }

    /// One mouse or keyboard action, from a phone or from the Claude agent.
    private func performInput(_ t: String, _ msg: [String: Any], _ d: DisplayInfo) {
            let target = point(msg, d)
            let b = msg["b"] as? String ?? "left"
            let mods = msg["mods"] as? [String] ?? []
            let flags = Input.flags(mods)
            let n = num(msg["n"]).map { min(max(Int($0), 1), 3) }
            switch t {
            case "move":
                if let target { Input.queue.async { Input.move(to: target, mods: flags) } }
            case "moveBy":
                let dx = num(msg["dx"]) ?? 0, dy = num(msg["dy"]) ?? 0
                Input.queue.async { Input.moveBy(dx: dx, dy: dy, within: d.bounds, mods: flags) }
            case "down":
                Input.queue.async {
                    if let target { Input.move(to: target, mods: flags) }
                    Input.button(b, down: true, count: n, mods: flags)
                }
            case "up":
                Input.queue.async {
                    if let target { Input.move(to: target, mods: flags) }
                    Input.button(b, down: false, mods: flags)
                }
            case "click":
                Input.queue.async {
                    if let target { Input.move(to: target, mods: flags) }
                    Input.click(b, count: n, mods: flags)
                }
            case "scroll":
                let dx = num(msg["dx"]) ?? 0, dy = num(msg["dy"]) ?? 0
                Input.queue.async { Input.scroll(dx: dx, dy: dy, mods: flags) }
            case "text":
                if let s = msg["s"] as? String, !s.isEmpty, s.count <= 20_000 { Input.queue.async { Input.type(s) } }
            case "key":
                if let k = msg["k"] as? String { Input.queue.async { Input.key(k, mods: mods) } }
            case "mod":
                if let k = msg["k"] as? String, let down = msg["down"] as? Bool {
                    Input.queue.async { Input.setModifier(k, down: down) }
                }
            default: break
            }
    }

    // MARK: For the Claude agent

    var hasClients: Bool { !clients.isEmpty }

    func broadcastAI(_ ev: [String: Any]) {
        broadcast(["t": "ai", "ev": ev])
    }

    /// The display the phones (and so the agent) are looking at.
    func displaySummary() -> (id: CGDirectDisplayID, index: Int, count: Int, name: String)? {
        let all = Displays.all()
        guard let d = currentDisplay(), let i = all.firstIndex(where: { $0.id == d.id }) else { return nil }
        return (d.id, i + 1, all.count, d.name)
    }

    func selectDisplay(index: Int) -> Bool {
        let all = Displays.all()
        guard index >= 1, index <= all.count else { return false }
        if all[index - 1].id != displayID {
            displayID = all[index - 1].id
            lastCursor = CGPoint(x: -1, y: -1)
            broadcast(hello())
            reconfigure()
        }
        return true
    }

    /// Shows the display that contains this point (global screen points). Returns its number.
    func selectDisplay(containing p: CGPoint) -> Int? {
        let all = Displays.all()
        guard let i = all.firstIndex(where: { $0.bounds.contains(p) }) else { return nil }
        _ = selectDisplay(index: i + 1)
        return i + 1
    }

    /// Whether the app Claude named is the app that is really in front. Forgiving about spelling
    /// ("VS Code" style nicknames aside): same name ignoring case and spaces, or one inside the other.
    static func sameApp(_ wanted: String, name: String, bundle: String) -> Bool {
        func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: ".app", with: "").filter { $0.isLetter || $0.isNumber } }
        let w = norm(wanted), n = norm(name)
        guard !w.isEmpty, !n.isEmpty else { return false }
        if w == n || (w.count >= 4 && n.contains(w)) || (n.count >= 4 && w.contains(n)) { return true }
        let last = norm(bundle.split(separator: ".").last.map(String.init) ?? "")
        return !last.isEmpty && (last == w || (w.count >= 4 && last.contains(w)))
    }

    /// Runs one input message from the agent. `done` gets nil on success, or why it could not be done.
    func agentInput(_ msg: [String: Any], display: Int?, expectApp: String?, done: @escaping (String?) -> Void) {
        // The agent's coordinates belong to the display its last screenshot showed. If a phone has
        // switched display since, the action would land on the wrong screen, so it is refused.
        if let display, display != 0, display != Int(displayID) {
            done("the display being shown has changed since your last screenshot; take a new screenshot first"); return
        }
        guard let t = msg["t"] as? String, ["move", "down", "up", "click", "scroll", "text", "key"].contains(t), let d = currentDisplay() else {
            done("that action is not supported"); return
        }
        // The person's Stop button floats over the screen and swallows Claude's clicks. Say so, or
        // Claude would believe a click that went nowhere.
        if ["down", "click"].contains(t), let p = point(msg, d), StopPanel.covers(p) {
            done("nothing was clicked: the person's floating Stop Claude button is at that spot. Do not try to move it. Reach the thing another way (a keyboard shortcut, or scroll or move the window), or ask the person with ask_user to drag the button aside"); return
        }
        guard Input.allowed else { done("Accessibility is switched off for \(Identity.name) on the Mac, so it cannot click or type"); return }
        Input.queue.async {
            // Never fight the person for the Mac: if they touched the keyboard or mouse a moment ago, hold off.
            if Input.personIsActive() {
                done("the person is using the Mac's keyboard or mouse right now, so nothing was sent. Wait a few seconds, take a new screenshot, and if this keeps happening ask them with ask_user"); return
            }
            // Keys go to whichever app is in front at that instant. Check it is the app Claude meant.
            if let expectApp, !expectApp.isEmpty {
                let front = DispatchQueue.main.sync { () -> (String, String) in
                    let a = NSWorkspace.shared.frontmostApplication
                    return (a?.localizedName ?? "", a?.bundleIdentifier ?? "")
                }
                if !Hub.sameApp(expectApp, name: front.0, bundle: front.1) {
                    done("nothing was sent: \(front.0.isEmpty ? "another app" : front.0) is in front now, not \(expectApp). Take a new screenshot before doing anything else"); return
                }
            }
            netQ.async {
                self.performInput(t, msg, d)
                Input.queue.async { done(nil) }   // answers once the action has actually been carried out
            }
        }
    }

    private func sendApps(to client: Client, after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let apps = Apps.list()
            netQ.async { client.send(["t": "apps", "apps": apps]) }
        }
    }
}
