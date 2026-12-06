import AppKit
@preconcurrency import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// One still picture of a display, for the Claude agent to look at.
enum Shot {
    static func capture(displayID: CGDirectDisplayID, maxEdge: Int, quality: Double = 0.8, done: @escaping (Data?, Int, Int, String?) -> Void) {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                    done(nil, 0, 0, "no display found"); return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                let longEdge = Double(max(display.width, display.height))
                let scale = min(1.0, Double(maxEdge) / longEdge)
                cfg.width = max(2, Int(Double(display.width) * scale))
                cfg.height = max(2, Int(Double(display.height) * scale))
                cfg.showsCursor = true
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
                    done(nil, 0, 0, "could not encode the picture"); return
                }
                CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { done(nil, 0, 0, "could not encode the picture"); return }
                done(out as Data, img.width, img.height, nil)
            } catch {
                done(nil, 0, 0, error.localizedDescription)
            }
        }
    }
}

/// Runs the Claude agent (a child process) and carries messages between it and the phones.
/// Lives on netQ.
final class AgentBridge {
    static let shared = AgentBridge()

    private var process: Process?
    private var toChild: FileHandle?
    private var buffer = Data()
    private var events: [[String: Any]] = []
    private(set) var state = "idle"
    private var saveQueued = false

    private var chatFile: URL { supportDir.appendingPathComponent("chat.json") }

    // MARK: Which Claude runs, and how hard it thinks

    static let models: [[String: String]] = [
        ["id": "claude-haiku-5-5", "name": "Fastest", "note": "Haiku 5.5"],
        ["id": "claude-sonnet-5-5", "name": "Balanced", "note": "Sonnet 5.5"],
        ["id": "claude-opus-5-5", "name": "Smartest", "note": "Opus 5.5"],
    ]
    static let efforts: [[String: String]] = [
        ["id": "low", "name": "Quick"], ["id": "medium", "name": "Normal"], ["id": "high", "name": "Careful"],
    ]
    /// `approve` is "ask" (terminal commands, file changes and the like wait for Allow on the phone)
    /// or "auto" (the person switched that off). It is asked for unless they chose otherwise.
    /// Unlike the other two it is kept in the app's preferences, not in ai-settings.json: that file
    /// is plain text which Claude could be talked into editing in an ordinary app.
    private var settings = (model: "claude-sonnet-5-5", effort: "low", approve: "ask")
    private let approveKey = "approvalsOff"
    private var settingsFile: URL { supportDir.appendingPathComponent("ai-settings.json") }

    private func loadSettings() {
        guard let data = try? Data(contentsOf: settingsFile),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return }
        if let m = j["model"], AgentBridge.models.contains(where: { $0["id"] == m }) { settings.model = m }
        if let e = j["effort"], AgentBridge.efforts.contains(where: { $0["id"] == e }) { settings.effort = e }
    }

    private func saveSettings() {
        UserDefaults.standard.set(settings.approve == "auto", forKey: approveKey)
        guard let data = try? JSONSerialization.data(withJSONObject: ["model": settings.model, "effort": settings.effort]) else { return }
        try? data.write(to: settingsFile, options: [.atomic])
    }

    private func configObject() -> [String: Any] {
        // "auth" says which sign-in Claude runs on, so the phone can show it. It is looked up each time.
        ["model": settings.model, "effort": settings.effort, "models": AgentBridge.models, "efforts": AgentBridge.efforts,
         "approve": settings.approve, "auth": Identity.hasAPIKey ? "api-key" : "claude"]
    }

    /// A short, text-only account of the conversation so far, for Claude to start a new session from.
    /// Screenshots are deliberately left out: carrying them along is what made every step slow.
    private func makeRecap() -> [[String: String]] {
        var pairs: [[String: String]] = []
        var lastReply: String?
        var questions: [String: String] = [:]   // open ask_user questions, by id
        var answers: [String] = []
        func closeRun(failed: Bool = false) {
            var parts: [String] = []
            if !answers.isEmpty { parts.append(answers.joined(separator: " ")) }
            if let r = lastReply { parts.append(r) }
            if failed { parts.append("(This task did not finish.)") }
            if !parts.isEmpty { pairs.append(["who": "claude", "text": String(parts.joined(separator: " ").prefix(700))]) }
            lastReply = nil
            answers = []
        }
        for ev in events {
            switch ev["k"] as? String {
            case "user":
                closeRun()
                pairs.append(["who": "user", "text": String((ev["text"] as? String ?? "").prefix(400))])
            case "text":
                lastReply = ev["text"] as? String   // the last thing Claude said in a run is its result
            case "ask":
                if (ev["kind"] as? String) == "question", let id = ev["id"] as? String { questions[id] = ev["title"] as? String ?? "" }
            case "asked":
                // What the person answered to a question matters later ("send him the invoice too").
                if let id = ev["id"] as? String, let q = questions.removeValue(forKey: id), let a = ev["answer"] as? String, a != "Not answered" {
                    answers.append("(You asked: \(q.prefix(160)) They answered: \(a.prefix(160)))")
                }
            case "done":
                closeRun()   // so that a follow-up sent during a run does not swallow this run's result
            case "error":
                closeRun(failed: true)
            default: break
            }
        }
        closeRun()
        var out = Array(pairs.suffix(16))   // about the last eight exchanges
        var total = out.reduce(0) { $0 + ($1["text"]?.count ?? 0) }
        while total > 6000, out.count > 2 { total -= out.removeFirst()["text"]?.count ?? 0 }
        while let first = out.first, first["who"] == "claude" { out.removeFirst() }   // never start with a reply to nothing
        return out
    }

    /// Brings back the conversation from before the helper was last restarted.
    private init() {
        loadSettings()
        if UserDefaults.standard.bool(forKey: approveKey) {
            settings.approve = "auto"
            Status.shared.approvalsOff = true
            log("approvals are OFF: Claude runs terminal commands and changes files without asking")
        }
        guard let data = try? Data(contentsOf: chatFile),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let old = saved["events"] as? [[String: Any]] else { return }
        events = Array(old.suffix(400))
        if (saved["state"] as? String ?? "idle") != "idle" {
            // The helper went down in the middle of a task; the task went with it.
            events.append(["k": "error", "ts": Int(Date().timeIntervalSince1970 * 1000),
                           "text": "This task was interrupted because \(Identity.name) restarted on the Mac. Send it again to carry on."])
        }
    }

    /// Writes the conversation to disk a moment after it changes.
    private func save(soon: Bool = true) {
        if soon {
            guard !saveQueued else { return }
            saveQueued = true
            netQ.asyncAfter(deadline: .now() + 1) { self.saveQueued = false; self.save(soon: false) }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["events": events, "state": state]) else { return }
        try? data.write(to: chatFile, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: chatFile.path)
    }
    /// Writes to the agent go through their own queue: if the agent stops reading, only this queue
    /// waits, never the one that serves the phones and the video.
    private let writeQ = DispatchQueue(label: "telehand.agent.write")

    private var supportDir: URL {
        Identity.supportDir
    }

    var isBusy: Bool { state != "idle" }

    // MARK: From the phone

    func handle(_ msg: [String: Any], from client: Client) {
        guard let op = msg["op"] as? String else { return }
        switch op {
        case "history":
            client.send(["t": "aiHistory", "events": events, "state": state, "config": configObject()])

        case "send":
            guard let text = (msg["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 8000 else { return }
            let recap = makeRecap()   // before this instruction is added to the log
            emit(["k": "user", "text": text])
            // An agent that is already running was checked when it started, but it can still load
            // more of its files later. If any were changed since, it is ended and not used.
            if let p = process, p.isRunning, let why = Seal.problem(.agent) {
                log("the running agent was ended: \(why)")
                emit(["k": "error", "text": why])
                emit(["k": "state", "state": "idle"])
                AgentBridge.end(p.processIdentifier)
                return
            }
            guard ensureRunning() else { return }
            Power.wakeDisplay()
            write(["op": "user", "text": text, "recap": recap])

        case "config":
            var changed = false
            if let m = msg["model"] as? String, AgentBridge.models.contains(where: { $0["id"] == m }), m != settings.model { settings.model = m; changed = true }
            if let e = msg["effort"] as? String, AgentBridge.efforts.contains(where: { $0["id"] == e }), e != settings.effort { settings.effort = e; changed = true }
            var refused = false
            if let a = msg["approve"] as? String, a == "ask" || a == "auto", a != settings.approve {
                if a == "auto" && client.onThisMac {
                    // Only a phone may switch approvals off. A page in a browser on this Mac could be
                    // Claude itself clicking, so it may switch them on but never off. (At the Mac, the
                    // person uses the menu, which only obeys a real hand.)
                    refused = true
                    log("refused: a page that could not be confirmed as a phone tried to switch approvals off")
                } else {
                    settings.approve = a
                    approveChanged()
                    changed = true
                }
            }
            if changed {
                saveSettings()
                write(["op": "config", "model": settings.model, "effort": settings.effort, "approve": settings.approve])
                log("Claude settings: \(settings.model), thinking \(settings.effort), approvals \(settings.approve == "auto" ? "OFF (runs without asking)" : "asked for")")
            }
            var ev = configObject()
            ev["k"] = "config"
            ev["ts"] = now()
            Hub.shared.broadcastAI(ev)   // settings, not chat: sent to the phones but not kept in the log
            if refused {
                ev["refused"] = "approve"
                client.send(["t": "ai", "ev": ev])   // only the page that asked is told why nothing changed
            }

        case "stop":
            requestStop()

        case "new":
            write(["op": "new"])
            events = []
            if state != "idle" { tasksEnded += 1 }
            state = "idle"
            showStopButton(false)
            save(soon: false)
            Hub.shared.broadcastAI(["k": "reset", "ts": now()])
            Hub.shared.broadcastAI(["k": "state", "state": "idle", "ts": now()])

        case "answer":
            guard let id = msg["id"] as? String else { return }
            // Allow has to come from a phone. In a page on this Mac it could be Claude answering its own question.
            if client.limited, (msg["allow"] as? Bool) == true {
                log("refused: a page on this Mac tried to tap Allow")
                return
            }
            var out: [String: Any] = ["op": "answer", "id": id]
            if let allow = msg["allow"] as? Bool { out["allow"] = allow }
            if let choice = msg["choice"] as? String { out["choice"] = String(choice.prefix(500)) }
            if let text = msg["text"] as? String { out["text"] = String(text.prefix(4000)) }
            write(out)

        default:
            break
        }
    }

    private func now() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// Approvals were just switched on or off. Unlike the model, that goes into the chat and the
    /// log: who would otherwise know it happened?
    private func approveChanged() {
        Status.shared.approvalsOff = settings.approve == "auto"
        emit(["k": "asked", "id": "approve-\(now())", "title": "Ask before commands and file changes", "answer": settings.approve == "auto" ? "Switched off" : "Switched on"])
    }

    /// The switch in the Mac's own menu. main.swift has already made sure a real hand pressed it.
    func setApproveFromMac(_ a: String) {
        guard a == "ask" || a == "auto", a != settings.approve else { return }
        settings.approve = a
        approveChanged()
        saveSettings()
        write(["op": "config", "model": settings.model, "effort": settings.effort, "approve": settings.approve])
        log("Claude settings, changed at the Mac: approvals \(a == "auto" ? "OFF (runs without asking)" : "asked for")")
        var ev = configObject()
        ev["k"] = "config"
        ev["ts"] = now()
        Hub.shared.broadcastAI(ev)
    }

    /// The Stop button on the Mac's own screen was pressed (or Stop Claude was chosen in the menu).
    func stopFromMac() {
        guard state != "idle" else { return }
        log("Stop pressed on the Mac")
        requestStop()
    }

    /// Ends the agent for good, together with what it started: Claude Code, and any command that is
    /// still running under it. Ending only the agent would leave those behind, still working.
    static func end(_ pid: pid_t) {
        var all: [pid_t] = []
        func gather(_ parent: pid_t, _ depth: Int) {
            guard depth < 12 else { return }
            var kids = [pid_t](repeating: 0, count: 1024)
            let n = proc_listchildpids(parent, &kids, Int32(MemoryLayout<pid_t>.size * kids.count))
            for k in kids.prefix(max(0, Int(n))) where k > 0 && !all.contains(k) { all.append(k); gather(k, depth + 1) }
        }
        gather(pid, 0)
        kill(pid, SIGKILL)
        for k in all { kill(k, SIGKILL) }
    }

    /// How many tasks have ended. Lets a delayed check tell "still the same task" from "a later one".
    private var tasksEnded = 0

    /// Asks the agent to stop. Stop must work even if the agent has hung and is not listening, so if
    /// the same task is still going after a while, the agent is ended. Its exit is what puts the
    /// chat back to idle and lets go of the mouse.
    private func requestStop() {
        write(["op": "stop"])
        guard state != "idle" else { return }
        let stuck = process, task = tasksEnded
        netQ.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.tasksEnded == task, self.state != "idle", let p = self.process, p === stuck, p.isRunning else { return }
            log("the agent did not stop in time; ending it")
            p.terminate()
            // An agent that is frozen does not even hear that. Two seconds later it is ended for good.
            netQ.asyncAfter(deadline: .now() + 2) { if p.isRunning { AgentBridge.end(p.processIdentifier) } }
        }
    }

    /// Shows the floating Stop button on the Mac while Claude is working or waiting for an answer.
    private func showStopButton(_ on: Bool) {
        DispatchQueue.main.async { StopPanel.shared.setVisible(on) }
    }

    /// Records an event and sends it to every phone.
    private func emit(_ event: [String: Any]) {
        var ev = event
        if ev["ts"] == nil { ev["ts"] = now() }
        if ev["k"] as? String == "state" {
            let next = ev["state"] as? String ?? "idle"
            if next != state {
                state = next
                if next == "idle" { tasksEnded += 1 }
                // Claude needs the screen awake to see it.
                Power.keepDisplayOn(next != "idle" || Hub.shared.hasClients)
                showStopButton(next == "working" || next == "asking")
            }
        } else {
            events.append(ev)
            if events.count > 400 { events.removeFirst(events.count - 400) }
        }
        save()
        Hub.shared.broadcastAI(ev)
    }

    // MARK: The child process

    private struct Config {
        let runtime: String
        let script: String
        let claude: String
        let model: String
    }

    private func loadConfig() -> Config? {
        let file = supportDir.appendingPathComponent("agent.json")
        guard let data = try? Data(contentsOf: file),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let runtime = j["runtime"], let script = j["script"], let claude = j["claude"],
              FileManager.default.isExecutableFile(atPath: runtime), FileManager.default.fileExists(atPath: script) else { return nil }
        return Config(runtime: runtime, script: script, claude: claude, model: j["model"] ?? "claude-opus-5-5")
    }

    private func ensureRunning() -> Bool {
        if let p = process, p.isRunning { return true }
        // The agent's own files decide what Claude may do. If they are not as installed, it does not start.
        if let why = Seal.problem(.agent) {
            log("the agent was not started: \(why)")
            emit(["k": "error", "text": why])
            emit(["k": "state", "state": "idle"])
            return false
        }
        guard let cfg = loadConfig() else {
            emit(["k": "error", "text": "The AI part of \(Identity.name) is not installed on this Mac."])
            emit(["k": "state", "state": "idle"])
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cfg.runtime)
        p.arguments = [cfg.script]
        p.currentDirectoryURL = URL(fileURLWithPath: cfg.script).deletingLastPathComponent()
        let home = NSHomeDirectory()
        // A clean environment on purpose: no stray API keys and no alternate Claude profile. The agent
        // uses this Mac's Claude Code sign-in, or the API key stored for this copy if there is one;
        // it looks that key up itself, by the name below, each time it starts a task.
        p.environment = [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "PATH": "\(home)/.local/bin:\(home)/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "TMPDIR": NSTemporaryDirectory(),
            "TELEHAND_CLAUDE": cfg.claude,
            // Where this copy keeps its things, so the agent never has to guess the app's name.
            "TELEHAND_SUPPORT": supportDir.path,
            "TELEHAND_WORKDIR": supportDir.appendingPathComponent("workspace").path,
            "TELEHAND_MODEL": settings.model,
            "TELEHAND_EFFORT": settings.effort,
            "TELEHAND_APPROVE": settings.approve,
            "TELEHAND_KEY_SERVICE": Identity.keyService,
        ]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        let logURL = Identity.logFile("-agent")
        let size = ((try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        if size > 5_000_000 { try? FileManager.default.removeItem(at: logURL) }   // start the log afresh once it passes 5 MB
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: logURL) {
            _ = try? h.seekToEnd()
            p.standardError = h
        }
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            netQ.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] done in
            netQ.async {
                guard let self, self.process === done else { return }
                self.process = nil
                self.toChild = nil
                self.buffer = Data()
                log("Claude agent exited with status \(done.terminationStatus)")
                Input.queue.async { Input.releaseAll() }   // in case it died in the middle of a drag
                if self.state != "idle" {
                    self.emit(["k": "error", "text": "Claude stopped unexpectedly. Send the instruction again."])
                    self.emit(["k": "state", "state": "idle"])
                }
            }
        }
        do {
            try p.run()
        } catch {
            emit(["k": "error", "text": "Could not start Claude on the Mac: \(error.localizedDescription)"])
            emit(["k": "state", "state": "idle"])
            return false
        }
        process = p
        toChild = stdin.fileHandleForWriting
        buffer = Data()
        log("Claude agent started (pid \(p.processIdentifier))")
        return true
    }

    func shutdown() {
        process?.terminate()
    }

    private func write(_ obj: [String: Any]) {
        guard let h = toChild, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        writeQ.async { try? h.write(contentsOf: data) }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer = Data(buffer[buffer.index(after: nl)...])
            guard !line.isEmpty, let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let op = msg["op"] as? String else { continue }
            if op == "event", let ev = msg["ev"] as? [String: Any] {
                emit(ev)
            } else if op == "req", let id = msg["id"] as? Int, let what = msg["do"] as? String {
                request(id, what, msg)
            }
        }
    }

    // MARK: Requests from the agent

    private func reply(_ id: Int, _ fields: [String: Any]) {
        var out = fields
        out["op"] = "reply"
        out["id"] = id
        write(out)
    }

    private func request(_ id: Int, _ what: String, _ msg: [String: Any]) {
        switch what {
        case "screenshot":
            guard CGPreflightScreenCaptureAccess() else {
                reply(id, ["error": "Screen Recording is switched off for \(Identity.name) on the Mac"]); return
            }
            guard let d = Hub.shared.displaySummary() else { reply(id, ["error": "no display found"]); return }
            let edge = min(max((msg["maxEdge"] as? Int) ?? 1456, 640), 2576)
            let quality = min(max((msg["quality"] as? NSNumber)?.doubleValue ?? 0.8, 0.3), 0.95)
            Shot.capture(displayID: d.id, maxEdge: edge, quality: quality) { data, w, h, err in
                let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.localizedName ?? "" }
                netQ.async {
                    guard let data else { self.reply(id, ["error": err ?? "screenshot failed"]); return }
                    self.reply(id, ["front": front, "jpeg": data.base64EncodedString(), "w": w, "h": h, "index": d.index, "count": d.count, "name": d.name, "display": Int(d.id)])
                }
            }

        case "input":
            guard let inner = msg["msg"] as? [String: Any] else { reply(id, ["error": "no input given"]); return }
            Hub.shared.agentInput(inner, display: msg["display"] as? Int, expectApp: msg["expect"] as? String) { err in
                netQ.async { self.reply(id, err.map { ["error": $0] } ?? ["ok": true]) }
            }

        case "apps":
            DispatchQueue.main.async {
                let apps = Apps.list().map { ["name": $0["name"] ?? "", "active": $0["active"] ?? false] }
                netQ.async { self.reply(id, ["apps": apps]) }
            }

        case "display":
            let index = (msg["index"] as? Int) ?? 0
            if Hub.shared.selectDisplay(index: index) { reply(id, ["ok": true]) }
            else { reply(id, ["error": "there is no display \(index)"]) }

        case "frontApp":
            DispatchQueue.main.async {
                let app = NSWorkspace.shared.frontmostApplication
                let name = app?.localizedName ?? ""
                let bundle = app?.bundleIdentifier ?? ""
                netQ.async { self.reply(id, name.isEmpty ? ["error": "no app is in front"] : ["name": name, "bundle": bundle]) }
            }

        case "front":
            // Show the display that holds the front app's window, so the agent sees what it just opened.
            DispatchQueue.main.async {
                let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
                var centre: CGPoint?
                if let pid, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                    for w in list {   // front to back
                        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                              let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                              let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"], width > 80, height > 60 else { continue }
                        centre = CGPoint(x: x + width / 2, y: y + height / 2)
                        break
                    }
                }
                netQ.async {
                    var out: [String: Any] = ["app": name]
                    if let centre, let index = Hub.shared.selectDisplay(containing: centre) { out["index"] = index }
                    self.reply(id, out)
                }
            }

        default:
            reply(id, ["error": "unknown request"])
        }
    }
}
