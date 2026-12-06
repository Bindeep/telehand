import CryptoKit
import Darwin
import Foundation
import Security

/// Notices when Telehand's own files have been changed since they were installed.
///
/// The phone page (web/) and the Claude agent (agent/, agent.json) sit in an ordinary folder. A
/// program, or Claude working Finder or a text editor, could change them, and a changed page or
/// agent could do anything: tap Allow for itself, or run whatever it likes. So install.sh takes a
/// fingerprint of those files (a "seal") and keeps it in the keychain, where an ordinary app cannot
/// quietly rewrite it. Before the helper serves the page or starts the agent it takes the
/// fingerprint again, and refuses if the two differ.
enum Seal {
    enum Part: String { case web, agent }

    /// Where the seal is kept: one keychain entry for this copy, written by install.sh.
    static var service: String { "\(Identity.bundleID).files" }

    private static let lock = NSLock()
    /// The quick look (names, sizes, dates) each part had when it last passed the full check.
    private static var passed: [Part: String] = [:]

    private static func roots(_ part: Part) -> [String] { part == .web ? ["web"] : ["agent", "agent.json"] }

    /// Every file and link under the part's roots, as paths relative to the support folder, in a
    /// fixed order. Finder's own .DS_Store files are left out: looking at a folder creates them.
    private static func entries(_ part: Part, under base: URL) -> [String] {
        var out: [String] = []
        let fm = FileManager.default
        for root in roots(part) {
            let url = base.appendingPathComponent(root)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            guard isDir.boolValue else { out.append(root); continue }
            guard let walk = fm.enumerator(atPath: url.path) else { continue }
            for case let rel as String in walk {
                if (rel as NSString).lastPathComponent == ".DS_Store" { continue }
                let full = url.appendingPathComponent(rel).path
                var st = stat()
                guard lstat(full, &st) == 0 else { continue }
                let kind = st.st_mode & S_IFMT
                if kind == S_IFREG || kind == S_IFLNK { out.append(root + "/" + rel) }
            }
        }
        return out.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// The full fingerprint of one part: every file's contents (and every link's target) and name.
    static func digest(_ part: Part, under base: URL = Identity.supportDir) -> String {
        var all = SHA256()
        for rel in entries(part, under: base) {
            let full = base.appendingPathComponent(rel).path
            var st = stat()
            var line = "?"
            if lstat(full, &st) == 0, st.st_mode & S_IFMT == S_IFLNK {
                line = "link:" + ((try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "?")
            } else if let h = FileHandle(forReadingAtPath: full) {
                var one = SHA256()
                var readAll = true
                while true {
                    // read(upToCount:) reports a failed read (the older readData would bring the app
                    // down), and gives nothing, or nil, at the end of the file. Only a thrown error
                    // counts as "could not be read"; the end of the file is the ordinary way out.
                    let more: Bool = autoreleasepool {
                        do {
                            guard let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                            one.update(data: chunk)
                            return true
                        } catch {
                            readAll = false
                            return false
                        }
                    }
                    if !more { break }
                }
                try? h.close()
                if readAll {
                    line = one.finalize().map { String(format: "%02x", $0) }.joined()
                    // Whether a file may be run is part of what it is.
                    line += st.st_mode & 0o111 != 0 ? " x" : " -"
                }
            }
            // The name ends with a zero byte, which no file name can contain, so that no name can
            // pass itself off as two entries.
            all.update(data: Data("\(line)  \(rel)\u{0}".utf8))
        }
        return all.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A quick look that changes whenever a file is added, removed, renamed, resized or re-saved.
    private static func glance(_ part: Part, under base: URL) -> String {
        var all = SHA256()
        for rel in entries(part, under: base) {
            var st = stat()
            guard lstat(base.appendingPathComponent(rel).path, &st) == 0 else { continue }
            all.update(data: Data("\(rel)\u{0}\(st.st_size)\t\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)\t\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)\t\(st.st_mode)\t\(st.st_dev)\t\(st.st_ino)\n".utf8))
        }
        return all.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// What install.sh wrote: "web=<fingerprint>;agent=<fingerprint>;tailscaled=<identity>". Read with the system's own
    /// `security` tool, the one that wrote it, so macOS never has to ask anyone for permission.
    /// The identities of the open-source Tailscale daemons known when install.sh last ran.
    /// Homebrew's build is not signed by Tailscale, so it cannot be recognised by a signature that
    /// names its maker. Instead the exact program is remembered: a look-alike, however it is named
    /// and wherever it is put, has a different identity.
    static func pinnedTailscaled() -> [String] {
        (storedValues()["tailscaled"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty && $0.allSatisfy(\.isHexDigit) }
    }

    /// The identity (code directory hash) of the program in a file, as hex, or nil if it has none.
    static func codeIdentity(ofFile path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// The identity of a running program, by its process number, or nil.
    static func codeIdentity(ofProcess pid: pid_t) -> String? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code else { return nil }
        var fixed: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(fixed, [], &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// The folders an open-source Tailscale daemon is installed into: Homebrew (both kinds of Mac),
    /// MacPorts, and the system's own. A program named tailscaled anywhere else is not considered.
    private static let tailscalePlaces = ["/opt/homebrew/", "/usr/local/", "/opt/local/", "/usr/bin/", "/usr/sbin/"]

    /// Every open-source Tailscale daemon this Mac has right now, with where it is: the ones
    /// installed in the usual places, and any that is running from one of those places. Both
    /// matter: after Tailscale is updated, the daemon that is running is still the old one until it
    /// is restarted. A program that only calls itself tailscaled, somewhere else, is left out.
    static func tailscaledNow() -> [(id: String, path: String)] {
        var found: [(id: String, path: String)] = []
        func add(_ id: String?, _ path: String) {
            guard let id, !found.contains(where: { $0.id == id }) else { return }
            found.append((id, path))
        }
        for p in ["/opt/homebrew/bin/tailscaled", "/usr/local/bin/tailscaled", "/opt/local/bin/tailscaled"] {
            let real = (p as NSString).resolvingSymlinksInPath
            if FileManager.default.isExecutableFile(atPath: real) { add(codeIdentity(ofFile: real), real) }
        }
        let need = proc_listallpids(nil, 0)
        if need > 0 {
            var pids = [pid_t](repeating: 0, count: Int(need) + 64)
            let n = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
            for pid in pids.prefix(max(0, Int(n))) where pid > 0 {
                var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
                let real = (String(cString: buf) as NSString).resolvingSymlinksInPath
                guard (real as NSString).lastPathComponent == "tailscaled", tailscalePlaces.contains(where: { real.hasPrefix($0) }) else { continue }
                add(codeIdentity(ofProcess: pid), real + " (running)")
            }
        }
        return found
    }

    private enum Stored { case values([String: String]), missing, unreadable }
    private static var storedCache: (at: Date, value: Stored)?

    /// Reads the keychain entry. The answer is kept for a few seconds, because several checks can
    /// follow each other closely and each read starts a program.
    private static func readStored() -> Stored {
        lock.lock()
        if let c = storedCache, Date().timeIntervalSince(c.at) < 5 { lock.unlock(); return c.value }
        lock.unlock()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-a", "seal", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        var value = Stored.unreadable
        if (try? p.run()) != nil {
            // A locked keychain makes this wait for someone to unlock it. Nothing here may wait that long.
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            if p.terminationStatus == 0 {
                var found: [String: String] = [:]
                for pair in String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 { found[String(kv[0])] = String(kv[1]) }
                }
                value = .values(found)
            } else if p.terminationStatus == 44 {   // `security` uses 44 for "no such entry"
                value = .missing
            }
        }
        lock.lock(); storedCache = (Date(), value); lock.unlock()
        return value
    }

    private static func storedValues() -> [String: String] {
        if case .values(let v) = readStored() { return v }
        return [:]
    }

    /// The answer for a part that did not match, kept so that the files are not read again and
    /// again while nothing about them, or about the seal, has changed.
    private static var failed: [Part: (key: String, why: String)] = [:]

    /// Nil when the part is as it was installed. Otherwise, in plain words, what is wrong.
    /// Cheap when nothing has changed since the last check; a changed part is read in full.
    static func problem(_ part: Part, under base: URL = Identity.supportDir) -> String? {
        let now = glance(part, under: base)
        lock.lock()
        let same = passed[part] == now
        lock.unlock()
        if same { return nil }
        let want: String
        switch readStored() {
        case .unreadable:
            return "\(Identity.name) could not read its seal from the keychain on the Mac (is the keychain locked?). Unlock the Mac and try again."
        case .missing:
            return "\(Identity.name)'s files on the Mac have no seal yet. On the Mac, run ./install.sh again."
        case .values(let v):
            guard let w = v[part.rawValue], !w.isEmpty else {
                return "\(Identity.name)'s files on the Mac have no seal yet. On the Mac, run ./install.sh again."
            }
            want = w
        }
        let key = now + "|" + want
        lock.lock()
        if let f = failed[part], f.key == key { lock.unlock(); return f.why }
        lock.unlock()
        guard digest(part, under: base) == want else {
            let why = "\(Identity.name)'s own files on the Mac were changed since they were installed. On the Mac, run ./install.sh again."
            lock.lock(); failed[part] = (key, why); lock.unlock()
            return why
        }
        lock.lock()
        passed[part] = now
        failed[part] = nil
        lock.unlock()
        return nil
    }

    /// The line install.sh stores: both fingerprints of the files as they are right now.
    static func line(under base: URL = Identity.supportDir) -> String {
        "web=\(digest(.web, under: base));agent=\(digest(.agent, under: base));tailscaled=\(tailscaledNow().map(\.id).joined(separator: ","))"
    }
}
