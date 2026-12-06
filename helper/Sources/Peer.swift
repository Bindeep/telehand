import Darwin
import Foundation
import Security

/// Finds out which program is at the other end of a connection that came from this Mac itself.
///
/// Requests that arrive through `tailscale serve` all come from this Mac, and the device that really
/// sent them is named in a header. Any program on the Mac can write that header, so it is only
/// believed when the connection really was made by Tailscale. This looks through the running
/// programs for the one that owns the other end of the connection.
enum Peer {
    /// The full path of the program whose TCP socket has local port `port` and is connected to
    /// `ourPort`, or nil when it cannot be found (for example when it belongs to another user).
    static func program(connectingFrom port: UInt16, to ourPort: UInt16) -> (path: String, pid: pid_t)? {
        let need = proc_listallpids(nil, 0)
        guard need > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(need) + 64)
        let n = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
        guard n > 0 else { return nil }
        let me = getpid()
        for pid in pids.prefix(Int(n)) where pid > 0 && pid != me {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }   // not ours to look at
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.size + 8)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(MemoryLayout<proc_fdinfo>.size * fds.count))
            guard got > 0 else { continue }
            for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let r = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
                guard r == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
                // The ports are kept in network byte order.
                let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_lport))
                let remote = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_fport))
                guard local == port, remote == ourPort else { continue }
                var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
                return (String(cString: path), pid)
            }
        }
        return nil
    }

    private static let lock = NSLock()
    private static var tailnet: Set<String> = []
    private static var tailnetAt = Date.distantPast
    private static var fetching = false

    /// This Mac's own addresses on the Tailscale network, asked from Tailscale itself. They are not
    /// always on a network interface: the open-source daemon in "userspace" mode has none. Without
    /// them, a program on this Mac that reached the helper through Tailscale would look like
    /// another device. Returns what is known now and never waits; `refreshTailnet` keeps it fresh.
    static func tailnetAddresses() -> (known: Bool, addresses: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        return (tailnetAt != .distantPast, tailnet)
    }

    /// Asks Tailscale for this Mac's addresses in the background, at most once every few minutes.
    static func refreshTailnet() {
        lock.lock()
        if fetching || Date().timeIntervalSince(tailnetAt) < 180 { lock.unlock(); return }
        fetching = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            var found: Set<String> = []
            let own = Identity.supportDir.appendingPathComponent("tailscale/tailscaled.sock").path
            let tools = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
            if let tool = tools.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: tool)
                p.arguments = (FileManager.default.fileExists(atPath: own) ? ["--socket=\(own)"] : []) + ["ip"]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil {
                    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: killer)
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    killer.cancel()
                    for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                        let t = line.trimmingCharacters(in: .whitespaces)
                        if isAddress(t) { found.insert(plainAddress(t)) }
                    }
                }
            }
            lock.lock()
            if !found.isEmpty || tailnetAt == .distantPast { tailnet = found }   // a failed ask does not wipe what was known
            tailnetAt = Date()
            fetching = false
            lock.unlock()
        }
    }

    /// Whether the running program is Tailscale's own, judged by what it is and not by its name
    /// or where it sits. The Tailscale app's parts must carry Tailscale's signature. The open-source
    /// daemon, which Homebrew builds itself, must be the very program that was there when
    /// install.sh last ran (see Seal.pinnedTailscaled). `.updated` means a daemon that is not that
    /// one: most often Tailscale was updated since, and install.sh has to be run again.
    enum Verdict { case tailscale, updated, other }

    static func judge(_ path: String, pid: pid_t) -> Verdict {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code else { return .other }
        func satisfies(_ text: String) -> Bool {
            var req: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else { return false }
            return SecCodeCheckValidity(code, [], req) == errSecSuccess
        }
        // Signed with an Apple-issued developer certificate belonging to Tailscale Inc.
        if satisfies("anchor apple generic and certificate leaf[subject.OU] = \"W5364U7YZB\"") { return .tailscale }
        guard (path as NSString).lastPathComponent == "tailscaled" else { return .other }
        return Seal.pinnedTailscaled().contains(where: { satisfies("cdhash H\"\($0)\"") }) ? .tailscale : .updated
    }
}
