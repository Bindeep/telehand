import AppKit
import CoreGraphics

let defaultPort: UInt16 = Identity.port
let showPanelNote = Notification.Name("\(Identity.bundleID).show")

/// What the menu shows. Written from netQ, read on the main thread.
final class Status {
    static let shared = Status()
    private let lock = NSLock()
    private var _code = ""
    private var _phones = 0
    private var _paired = 0
    private var _pairingUntil = Date.distantPast
    private var _approvalsOff = false
    /// True when the person has switched off the Allow step for commands and file changes.
    var approvalsOff: Bool { get { lock.lock(); defer { lock.unlock() }; return _approvalsOff } set { lock.lock(); _approvalsOff = newValue; lock.unlock() } }
    var pairingUntil: Date { get { lock.lock(); defer { lock.unlock() }; return _pairingUntil } set { lock.lock(); _pairingUntil = newValue; lock.unlock() } }
    var code: String { get { lock.lock(); defer { lock.unlock() }; return _code } set { lock.lock(); _code = newValue; lock.unlock() } }
    var phones: Int { get { lock.lock(); defer { lock.unlock() }; return _phones } set { lock.lock(); _phones = newValue; lock.unlock() } }
    var paired: Int { get { lock.lock(); defer { lock.unlock() }; return _paired } set { lock.lock(); _paired = newValue; lock.unlock() } }
}

func argValue(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// Every address this Mac itself answers to, IPv4 and IPv6, loopback included.
func ownAddresses() -> Set<String> {
    var out: Set<String> = ["127.0.0.1", "::1", "localhost"]
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
    defer { freeifaddrs(ifaddr) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        defer { p = cur.pointee.ifa_next }
        guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            out.insert(plainAddress(String(cString: host)))
        }
    }
    return out
}

func lanAddresses() -> [String] {
    var out: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
    defer { freeifaddrs(ifaddr) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        defer { p = cur.pointee.ifa_next }
        let flags = Int32(cur.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            out.append(String(cString: host))
        }
    }
    return out
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let server = Server()
    private var auth: Auth!
    private var webDir: URL!
    /// False when the page comes from a folder given with --web, for working on it: that is not sealed.
    private var webIsSealed = true
    private var port = defaultPort

    private var lanOn: Bool {
        get { UserDefaults.standard.bool(forKey: "allowWiFi") }
        set { UserDefaults.standard.set(newValue, forKey: "allowWiFi") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if !Identity.startedAtLogin, let p = argValue("--port"), let n = UInt16(p) { port = n }
        if !Identity.startedAtLogin, let w = argValue("--web") {
            webDir = URL(fileURLWithPath: w, isDirectory: true)
            webIsSealed = false
        } else {
            // The phone app's files live outside the app bundle, so updating them never touches the
            // helper's signature (and so never resets its macOS permissions).
            webDir = Identity.supportDir.appendingPathComponent("web", isDirectory: true)
        }
        log("\(Identity.name) starting; phone app files from \(webDir.path)")

        Displays.refreshNames()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            Displays.refreshNames()
            StopPanel.shared.screensChanged()
        }
        Power.keepSystemAwake()
        Voice.requestPermission()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: Identity.name)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        // Opening Telehand again (Spotlight, Finder, Launchpad) lands here: the second copy asks this
        // one to show itself and quits. It is the way in when the menu bar icon is hidden by the notch.
        DistributedNotificationCenter.default().addObserver(forName: showPanelNote, object: nil, queue: .main) { [weak self] _ in
            self?.showPanel()
        }

        let lan = lanOn
        netQ.async {
            self.auth = Auth()
            // --print-code is for testing: it opens pairing at launch and writes the code to the log.
            let testing = CommandLine.arguments.contains("--print-code") && !Identity.startedAtLogin
            self.auth.onChange = {
                Status.shared.code = self.auth.code
                Status.shared.paired = self.auth.phoneCount
                Status.shared.pairingUntil = self.auth.openUntil
                if testing, self.auth.pairingOpen { log("pairing code: \(self.auth.code)") }
            }
            if testing { self.auth.openPairing() }
            Status.shared.code = self.auth.code
            Status.shared.paired = self.auth.phoneCount
            Status.shared.pairingUntil = self.auth.openUntil
            _ = AgentBridge.shared   // so that the menu knows from the start whether approvals are off
            // Reading every file of the agent takes a second or two. Done now, in the background,
            // the first instruction does not have to wait for it.
            DispatchQueue.global(qos: .utility).async {
                if let why = Seal.problem(.agent) { log("check of the agent's files: \(why)") }
                // A phone that comes in through a Tailscale daemon the installer never saw can only
                // watch and chat. Say so here, where the reason is easy to find.
                let pinned = Seal.pinnedTailscaled()
                let unknown = Seal.tailscaledNow().filter { !pinned.contains($0.id) }
                if !unknown.isEmpty {
                    log("the Tailscale daemon on this Mac is not the one \(Identity.name) was installed with (was Tailscale updated?). Phones coming through it can only watch and chat until ./install.sh is run again")
                }
            }
            Peer.refreshTailnet()
            Hub.shared.onClientsChanged = { n in
                Status.shared.phones = n
                DispatchQueue.main.async { self.refreshIcon() }
            }
            self.server.handler = { req, conn in self.route(req, conn) }
            self.server.start(port: self.port, lan: lan)
        }
    }

    private func refreshIcon() {
        let name = Status.shared.phones > 0 ? "iphone.radiowaves.left.and.right.circle.fill" : "iphone.radiowaves.left.and.right"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: Identity.name)
    }

    func applicationWillTerminate(_ note: Notification) {
        netQ.sync { AgentBridge.shared.shutdown() }
    }

    // MARK: Requests (netQ)

    /// Only answer when the browser asked for this Mac by one of its own names. A hostile web page
    /// that points its own domain at 127.0.0.1 arrives with that domain in Host and is turned away.
    private func hostAllowed(_ req: HTTPRequest) -> Bool {
        guard var host = req.headers["host"]?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = String(host[...end])
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        if host == "localhost" || host == "127.0.0.1" || host == "[::1]" { return true }
        if host.hasSuffix(".ts.net") { return true }
        if host == ProcessInfo.processInfo.hostName.lowercased() { return true }
        return lanAddresses().contains(host)
    }

    /// Whether the page asking runs on this Mac itself (a browser here) and not on a phone, and why.
    /// Claude can work a browser on the Mac, so such a page must not be able to do what only the
    /// person may do: switch approvals off, tap Allow, or work the mouse and keyboard. When it
    /// cannot be told, the answer is "this Mac".
    private func origin(_ req: HTTPRequest, _ conn: Connection) -> (onThisMac: Bool, why: String) {
        let own = ownAddresses()
        guard let peer = conn.peerAddress, isAddress(peer) else { return (true, "the sender's address could not be read") }
        guard own.contains(peer) else { return (false, "from \(peer) over the network") }
        // Through `tailscale serve` every request arrives from this Mac, and the device that really
        // sent it is named in X-Forwarded-For. Any program on the Mac can write that header, so it
        // counts only when the connection was really made by Tailscale. The last entry is the one
        // Tailscale itself wrote; anything before it came from whoever sent the request.
        Peer.refreshTailnet()
        guard let last = req.headers["x-forwarded-for"]?.split(separator: ",").last else { return (true, "directly from this Mac") }
        guard let port = conn.peerPort, let program = Peer.program(connectingFrom: port, to: self.port) else {
            return (true, "it names another sender, but the program that connected could not be looked at")
        }
        switch Peer.judge(program.path, pid: program.pid) {
        case .tailscale: break
        case .updated:
            return (true, "through a Tailscale program that is not the one \(Identity.name) was installed with. If Tailscale was updated, run ./install.sh on the Mac again")
        case .other:
            return (true, "it names another sender, but came from \((program.path as NSString).lastPathComponent), not from Tailscale")
        }
        let sender = last.trimmingCharacters(in: .whitespaces)
        guard isAddress(sender) else { return (true, "through Tailscale, with a sender that is not an address") }
        let tailnet = Peer.tailnetAddresses()
        // Until Tailscale has said which addresses are this Mac's own, nobody is taken for another device.
        guard tailnet.known else { return (true, "through Tailscale, before this Mac's own Tailscale addresses were known") }
        let plain = plainAddress(sender)
        if own.contains(plain) || tailnet.addresses.contains(plain) { return (true, "through Tailscale from \(plain), which is this Mac itself") }
        return (false, "through Tailscale from \(plain)")
    }

    /// The pairing token from the cookie, if there is a valid one. A browser can hold several cookies
    /// with this name (another machine on the same domain can plant a junk one), so each is tried.
    private func cookieToken(_ req: HTTPRequest) -> String? {
        for part in (req.headers["cookie"] ?? "").split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == "pm_token", auth.valid(String(kv[1])) { return String(kv[1]) }
        }
        return nil
    }

    /// The pairing cookie: kept for ten years, not readable by page scripts, never sent to other sites.
    /// Only handed out over HTTPS (the Tailscale address). On plain http://localhost it is withheld:
    /// cookies ignore port numbers, so every other program serving pages on this Mac would be sent it.
    private func cookie(_ token: String, _ req: HTTPRequest) -> [String: String] {
        guard (req.headers["x-forwarded-proto"] ?? "").lowercased() == "https" else { return [:] }
        return ["Set-Cookie": "pm_token=\(token); Max-Age=315360000; Path=/; HttpOnly; SameSite=Strict; Secure"]
    }

    private func bareHost(_ value: String?) -> String? {
        guard var host = value?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") { host = String(host[...end]) }
        else if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        return host
    }

    /// True when the page asking is the one this helper served: same host and same port. Comparing the
    /// host alone is not enough, because another program on another port of the same machine shares it.
    private func sameOrigin(_ req: HTTPRequest) -> Bool {
        guard let origin = req.headers["origin"], let url = URL(string: origin), let host = url.host?.lowercased() else { return false }
        let scheme = (url.scheme ?? "").lowercased()
        func withPort(_ authority: String, _ scheme: String) -> String {
            let a = authority.lowercased()
            let hasPort = a.hasPrefix("[") ? a.contains("]:") : a.contains(":")
            return hasPort ? a : a + (scheme == "https" ? ":443" : ":80")
        }
        let from = withPort(url.port.map { "\(host):\($0)" } ?? host, scheme)
        let proto = (req.headers["x-forwarded-proto"] ?? "http").lowercased()
        let here = [req.headers["host"], req.headers["x-forwarded-host"]].compactMap { $0 }.filter { !$0.isEmpty }.map { withPort($0, proto) }
        if here.contains(from) { return true }
        log("cookie sign-in refused: page origin \(from) is not this address \(here)")
        return false
    }

    private func route(_ req: HTTPRequest, _ conn: Connection) {
        guard hostAllowed(req) else {
            conn.respond(status: 403, body: Data("wrong host".utf8))
            return
        }
        switch (req.method, req.path) {
        case ("POST", "/api/pair"):
            // Requiring JSON means another website cannot post here blindly; browsers ask first, and get no.
            guard (req.headers["content-type"] ?? "").lowercased().hasPrefix("application/json") else {
                conn.respondJSON(status: 400, ["error": "expected JSON"])
                return
            }
            let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
            let code = (body["code"] as? String ?? "").filter { $0.isNumber }
            let name = body["name"] as? String ?? "Phone"
            switch auth.pair(code: code, name: name) {
            case .ok(let token):
                Status.shared.paired = auth.phoneCount
                log("paired a new phone: \(name)")
                DispatchQueue.main.async { self.flash("Paired: \(name.prefix(24))") }
                conn.respondJSON(status: 200, ["token": token, "name": Hub.shared.macName], extra: cookie(token, req))
            case .closed:
                conn.respondJSON(status: 403, ["error": "pairing closed"])
            case .wrong:
                conn.respondJSON(status: 403, ["error": "wrong code"])
            case .locked:
                conn.respondJSON(status: 429, ["error": "too many tries"])
            }

        case ("GET", "/api/check"):
            if let given = req.query["token"] {
                // A token that was given and is wrong is refused outright; the phone then tries its cookie on its own.
                guard auth.valid(given) else { conn.respondJSON(status: 401, ["ok": false]); return }
                // A phone that paired before cookies existed gets one now, so the home-screen icon and Safari share it.
                conn.respondJSON(status: 200, ["ok": true, "name": Hub.shared.macName], extra: cookie(given, req))
            } else if cookieToken(req) != nil {
                conn.respondJSON(status: 200, ["ok": true, "name": Hub.shared.macName, "cookie": true])
            } else {
                conn.respondJSON(status: 401, ["ok": false])
            }

        case ("POST", "/api/forget"):
            guard (req.headers["content-type"] ?? "").lowercased().hasPrefix("application/json") else {
                conn.respondJSON(status: 400, ["error": "expected JSON"]); return
            }
            auth.revoke(cookieToken(req))
            if let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any], let t = body["token"] as? String, !t.isEmpty {
                auth.revoke(t)
            }
            Hub.shared.disconnectAll()   // phones that are still paired reconnect by themselves within a second
            Status.shared.paired = auth.phoneCount
            conn.respondJSON(status: 200, ["ok": true], extra: ["Set-Cookie": "pm_token=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict"])

        case ("GET", "/ws"):
            let byToken = auth.valid(req.query["token"])
            // Signing in with the cookie is only for our own page: the browser adds the cookie by itself,
            // so the request must come from a page served by this same address.
            let byCookie = !byToken && req.query["token"] == nil && cookieToken(req) != nil && sameOrigin(req)
            let from = origin(req, conn)
            guard byToken || byCookie else {
                log("turned away a page that is not paired (\(from.why))")
                conn.respondJSON(status: 401, ["ok": false])
                return
            }
            if conn.upgradeToWebSocket(req) {
                log(from.onThisMac ? "a page on this Mac itself connected: \(from.why). It may watch and chat only"
                                   : "a phone connected: \(from.why)")
                Hub.shared.attach(conn, server: server, onThisMac: from.onThisMac, why: from.why)
            }

        case ("GET", _), ("HEAD", _):
            serveFile(req.path, conn)

        default:
            conn.respond(status: 405, body: Data("not allowed".utf8))
        }
    }

    private func serveFile(_ path: String, _ conn: Connection) {
        var rel = path == "/" ? "index.html" : String(path.dropFirst())
        if rel.hasSuffix("/") { rel += "index.html" }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty || $0.hasPrefix(".") }) else {
            conn.respond(status: 404, body: Data("not found".utf8)); return
        }
        // A changed page could do anything in the person's name, so it is not served at all.
        if webIsSealed, let why = Seal.problem(.web) {
            log("the phone page was not served: \(why)")
            let page = "<!doctype html><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\"><title>\(Identity.name)</title>"
                + "<body style=\"font:17px/1.45 -apple-system,system-ui,sans-serif;background:#0a0b0e;color:#eef1f6;padding:32px 22px\">"
                + "<h1 style=\"font-size:20px\">\(Identity.name) is not safe to use right now</h1><p>\(why)</p>"
                + "<p style=\"color:#9aa3b2\">Nothing was changed by this message. The page is held back so that a changed copy cannot act in your name.</p>"
            conn.respond(status: rel.hasSuffix(".html") ? 200 : 503, type: "text/html; charset=utf-8", body: Data(page.utf8))
            return
        }
        let file = webDir.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: file) else {
            conn.respond(status: 404, body: Data("not found".utf8)); return
        }
        let types = [
            "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
            "json": "application/json", "webmanifest": "application/manifest+json", "png": "image/png",
            "svg": "image/svg+xml", "ico": "image/x-icon", "jpg": "image/jpeg", "woff2": "font/woff2",
        ]
        conn.respond(status: 200, type: types[file.pathExtension.lowercased()] ?? "application/octet-stream", body: data)
    }

    // MARK: Menu (main thread)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let phones = Status.shared.phones
        add(menu, phones > 0 ? "\(phones) phone\(phones == 1 ? "" : "s") connected" : "Ready, no phone connected")
        let left = Status.shared.pairingUntil.timeIntervalSinceNow
        if left > 0 {
            add(menu, "Pairing code: \(spacedCode(Status.shared.code))   (\(Int(left / 60) + 1) min left)")
            add(menu, "Stop pairing", #selector(stopPairing))
        } else {
            add(menu, "Pair a phone…", #selector(pairPhone))
        }
        if StopPanel.shared.isShowing {
            menu.addItem(.separator())
            let stop = add(menu, "Stop Claude", #selector(StopPanel.stop))
            stop.target = StopPanel.shared
        }
        menu.addItem(.separator())

        let screenOK = CGPreflightScreenCaptureAccess()
        let inputOK = AXIsProcessTrusted()
        add(menu, screenOK ? "Screen Recording: on" : "Screen Recording: OFF. Click to turn on…", screenOK ? nil : #selector(openScreenSettings))
        add(menu, inputOK ? "Accessibility: on" : "Accessibility: OFF. Click to turn on…", inputOK ? nil : #selector(openAccessSettings))
        menu.addItem(.separator())

        // The same switch as More → Claude on the phone. Here it only obeys a real hand on this Mac.
        let ask = add(menu, "Ask before commands and file changes", #selector(toggleApprovals))
        ask.state = Status.shared.approvalsOff ? .off : .on
        menu.addItem(.separator())

        add(menu, "Open on this Mac", #selector(openLocal))
        let wifi = add(menu, "Allow phones on the same Wi-Fi (not encrypted)", #selector(toggleLAN))
        wifi.state = lanOn ? .on : .off
        if lanOn {
            for ip in lanAddresses() {
                let m = add(menu, "   http://\(ip):\(port)   (click to copy)", #selector(copyTitle(_:)))
                m.representedObject = "http://\(ip):\(port)"
            }
        }
        menu.addItem(.separator())
        let paired = Status.shared.paired
        add(menu, "Forget paired phones (\(paired))", paired > 0 ? #selector(forgetPhones) : nil)
        add(menu, "Quit \(Identity.name) (until next login)", #selector(quit))
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: action, keyEquivalent: "")
        m.target = self
        m.isEnabled = action != nil
        menu.addItem(m)
        return m
    }

    /// True when the click or key press being handled came from the Mac's own mouse, trackpad or
    /// keyboard, and not from an event this app posted for Claude or for a phone.
    private func realHand() -> Bool {
        // The event must be the press that just happened: a click or a key, not something older
        // left over from before (an action can also be fired with no press at all).
        guard let e = NSApp.currentEvent, [.leftMouseUp, .leftMouseDown, .rightMouseUp, .keyDown, .keyUp].contains(e.type),
              ProcessInfo.processInfo.systemUptime - e.timestamp < 2, let cg = e.cgEvent else { return false }
        return cg.getIntegerValueField(.eventSourceUserData) != Input.ownEventTag
    }

    @objc private func toggleApprovals() {
        if Status.shared.approvalsOff {   // back to asking: always allowed, no questions
            netQ.async { AgentBridge.shared.setApproveFromMac("ask") }
            return
        }
        guard realHand() else { log("ignored: the approvals switch in the menu was not pressed by a real hand"); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop asking before commands and file changes?"
        alert.informativeText = "Claude will run terminal commands, change and read your files, open web addresses and work inside System Settings and Passwords without showing you first. Text on a web page or in an email it reads could trick it into doing harm, and a command is usually finished before you could press Stop.\n\nThis stays off until you switch it back on, here or on a phone."
        alert.addButton(withTitle: "Keep asking")
        alert.addButton(withTitle: "Stop asking")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard realHand() else { log("ignored: Stop asking was not pressed by a real hand"); return }
        netQ.async { AgentBridge.shared.setApproveFromMac("auto") }
    }

    @objc private func openScreenSettings() {
        _ = CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openAccessSettings() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openLocal() {
        NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!)
    }

    @objc private func toggleLAN() {
        guard lanOn || realHand() else { log("ignored: the Wi-Fi switch was not pressed by a real hand"); return }   // switching it off is always fine
        lanOn.toggle()
        let lan = lanOn
        netQ.async { self.server.start(port: self.port, lan: lan) }
    }

    @objc private func copyTitle(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc private func forgetPhones() {
        netQ.async {
            self.auth.forgetAll()
            Hub.shared.disconnectAll()
        }
    }

    /// macOS calls this when the app is opened while it is already running (Spotlight, Finder, Launchpad).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    private var panelOpen = false

    /// A small window with the same things as the menu, for when the menu bar icon cannot be reached.
    private func showPanel() {
        guard !panelOpen else { NSApp.activate(ignoringOtherApps: true); return }
        panelOpen = true
        defer { panelOpen = false }
        let phones = Status.shared.phones
        let alert = NSAlert()
        alert.messageText = "\(Identity.name) is running"
        alert.informativeText = [
            "Screen Recording: \(CGPreflightScreenCaptureAccess() ? "on" : "OFF")",
            "Accessibility: \(AXIsProcessTrusted() ? "on" : "OFF")",
            "Phones connected now: \(phones)",
            "Phones paired: \(Status.shared.paired)",
        ].joined(separator: "\n")
        alert.addButton(withTitle: "Pair a phone…")
        alert.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { pairPhone() }
    }

    private func spacedCode(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }

    @objc private func pairPhone() {
        // Pairing lets a new device in. Claude can click this menu, so it only opens for a real hand.
        guard realHand() else { log("ignored: Pair a phone was not pressed by a real hand"); return }
        netQ.async {
            self.auth.openPairing()
            let code = self.auth.code
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Pairing code: \(self.spacedCode(code))"
                alert.informativeText = "Type this code in \(Identity.name) on your phone. It pairs one phone and stops working after 5 minutes."
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func stopPairing() {
        netQ.async { self.auth.closePairing() }
    }

    /// Shows a short note next to the menu bar icon, so a new pairing never happens unseen.
    private func flash(_ text: String) {
        item.button?.title = " " + text
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.item.button?.title = "" }
    }

    @objc private func quit() {
        // The login item keeps the helper running, so a plain quit would come straight back.
        // Unload the login item for this session instead; it returns at the next login.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(Identity.bundleID)"]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
    }
}

// install.sh asks for the fingerprint of the installed files, to keep it as their seal (see Seal).
// Nothing else happens in this mode: no window, no network, no second copy.
if CommandLine.arguments.contains("--digest") {
    print(Seal.line())
    exit(0)
}
// And for the Tailscale programs it would trust, one per line: "<identity> <where it is>".
if CommandLine.arguments.contains("--tailscale-programs") {
    for t in Seal.tailscaledNow() { print("\(t.id) \(t.path)") }
    exit(0)
}

// Only one copy runs. The copy started at login is the one that stays; any other copy just asks
// it to show its window and quits.
let startedAtLogin = Identity.startedAtLogin
let otherCopies = NSRunningApplication.runningApplications(withBundleIdentifier: Identity.bundleID)
    .filter { $0.processIdentifier != getpid() }
// A copy started with its own --port is a deliberate second copy (used for testing) and is left alone.
if !otherCopies.isEmpty, argValue("--port") == nil {
    if startedAtLogin {
        otherCopies.forEach { $0.terminate() }
    } else {
        DistributedNotificationCenter.default().postNotificationName(showPanelNote, object: nil, userInfo: nil, deliverImmediately: true)
        exit(0)
    }
}

signal(SIGPIPE, SIG_IGN)   // writing to a Claude agent that has just exited must not kill the helper

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
