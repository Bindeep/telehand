import Foundation
import Network
import CryptoKit

/// Every connection, client and auth object lives on this one queue.
let netQ = DispatchQueue(label: "telehand.net", qos: .userInteractive)

private let logFile: FileHandle? = {
    let url = Identity.logFile()
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    let h = try? FileHandle(forWritingTo: url)
    _ = try? h?.seekToEnd()
    return h
}()
private let logLock = NSLock()

func log(_ s: String) {
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(s)\n"
    let data = line.data(using: .utf8)!
    logLock.lock(); defer { logLock.unlock() }
    FileHandle.standardError.write(data)
    try? logFile?.write(contentsOf: data)
}

/// One spelling for each address, so that two ways of writing the same one compare equal: no
/// interface name ("%en0"), no IPv4-inside-IPv6 wrapping, and the system's own way of printing it.
/// Text that is not an address comes back in lower case, unchanged otherwise.
func plainAddress(_ text: String) -> String {
    var a = text.lowercased()
    if let pct = a.firstIndex(of: "%") { a = String(a[..<pct]) }
    if a.hasPrefix("["), a.hasSuffix("]") { a = String(a.dropFirst().dropLast()) }
    var v4 = in_addr(), v6 = in6_addr()
    if inet_pton(AF_INET, a, &v4) == 1 {
        var out = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &v4, &out, socklen_t(out.count)) != nil ? String(cString: out) : a
    }
    if inet_pton(AF_INET6, a, &v6) == 1 {
        // An IPv4 address carried inside an IPv6 one (::ffff:a.b.c.d) is that IPv4 address.
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff { return "\(b[12]).\(b[13]).\(b[14]).\(b[15])" }
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return inet_ntop(AF_INET6, &v6, &out, socklen_t(out.count)) != nil ? String(cString: out) : a
    }
    return a
}

/// True when the text really is an IPv4 or IPv6 address.
func isAddress(_ text: String) -> Bool {
    var v4 = in_addr(), v6 = in6_addr()
    return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
}

struct HTTPRequest {
    var method = ""
    var path = ""
    var query: [String: String] = [:]
    var headers: [String: String] = [:]   // keys lower-cased
    var body = Data()
}

/// One TCP connection. Starts as HTTP; may be upgraded to a WebSocket.
final class Connection {
    let conn: NWConnection
    private var buffer = [UInt8]()
    private var isWS = false
    private(set) var closed = false
    /// Bytes handed to the network but not yet sent. Used to drop video when the phone is slow.
    private(set) var pendingBytes = 0
    private var fragOpcode: UInt8 = 0
    private var fragData = [UInt8]()

    var onRequest: ((HTTPRequest, Connection) -> Void)?
    var onText: ((String) -> Void)?
    var onClose: (() -> Void)?
    /// Called whenever any bytes arrive, even part of a large message that is still coming in.
    var onBytes: (() -> Void)?

    init(_ conn: NWConnection) { self.conn = conn }

    /// The address at the other end, as plain text ("127.0.0.1", "192.168.1.20", "fe80::1"), or nil
    /// when it cannot be told.
    var peerAddress: String? {
        guard case let .hostPort(host, _) = conn.endpoint else { return nil }
        switch host {
        case .ipv4(let a): return plainAddress("\(a)")
        case .ipv6(let a): return plainAddress("\(a)")
        case .name(let n, _): return plainAddress(n)
        @unknown default: return nil
        }
    }

    /// The port the other end connected from, or nil when it cannot be told.
    var peerPort: UInt16? {
        guard case let .hostPort(_, port) = conn.endpoint else { return nil }
        return port.rawValue
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        conn.start(queue: netQ)
        receive()
        // A plain web request is over in milliseconds. Anything still not a live link after 15 seconds
        // is a stuck or hostile connection, so it is dropped rather than left holding a socket.
        netQ.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.isWS else { return }
            self.close()
        }
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.onBytes?()
                self.buffer.append(contentsOf: data)
                if self.isWS { self.parseFrames() } else { self.parseHTTP() }
            }
            if done || err != nil { self.close(); return }
            self.receive()
        }
    }

    // MARK: HTTP

    private func parseHTTP() {
        guard let end = findHeaderEnd() else {
            if buffer.count > 32 * 1024 { close() }
            return
        }
        guard let head = String(bytes: buffer[0..<end], encoding: .utf8) else { close(); return }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { close(); return }
        var req = HTTPRequest()
        req.method = String(first[0])
        let target = String(first[1])
        if let q = target.firstIndex(of: "?") {
            req.path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let k0 = kv.first else { continue }   // a pair that is only "="
                let k = String(k0).removingPercentEncoding ?? String(k0)
                let v = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                req.query[k] = v
            }
        } else {
            req.path = target
        }
        req.path = req.path.removingPercentEncoding ?? req.path
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = line[..<c].lowercased()
            let v = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
            req.headers[k] = v
        }
        let bodyLen = Int(req.headers["content-length"] ?? "0") ?? 0
        guard bodyLen >= 0, bodyLen <= 64 * 1024 else { close(); return }
        let bodyStart = end + 4
        guard buffer.count >= bodyStart + bodyLen else { return }   // wait for the rest
        req.body = Data(buffer[bodyStart..<(bodyStart + bodyLen)])
        buffer.removeFirst(bodyStart + bodyLen)
        onRequest?(req, self)
    }

    private func findHeaderEnd() -> Int? {
        guard buffer.count >= 4 else { return nil }
        var i = 0
        let n = buffer.count - 3
        while i < n {
            if buffer[i] == 13, buffer[i + 1] == 10, buffer[i + 2] == 13, buffer[i + 3] == 10 { return i }
            i += 1
        }
        return nil
    }

    func respond(status: Int, type: String = "text/plain; charset=utf-8", body: Data, extra: [String: String] = [:]) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 429: reason = "Too Many Requests"
        default: reason = "Error"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        // Finish our side cleanly (FIN after the data), then drop the connection once the other side has
        // closed too, or after a second.
        conn.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            netQ.asyncAfter(deadline: .now() + 1) { self?.close() }
        })
    }

    func respondJSON(status: Int, _ obj: [String: Any], extra: [String: String] = [:]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        respond(status: status, type: "application/json", body: data, extra: extra)
    }

    // MARK: WebSocket

    /// Answers the upgrade request. Returns false (and closes) when the request is not a valid upgrade.
    func upgradeToWebSocket(_ req: HTTPRequest) -> Bool {
        guard (req.headers["upgrade"] ?? "").lowercased() == "websocket",
              let key = req.headers["sec-websocket-key"] else {
            respond(status: 400, body: Data("expected a WebSocket".utf8))
            return false
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let accept = Data(digest).base64EncodedString()
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        isWS = true
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
        if !buffer.isEmpty { parseFrames() }
        return true
    }

    private func parseFrames() {
        while !closed {
            guard buffer.count >= 2 else { return }
            let b0 = buffer[0], b1 = buffer[1]
            let fin = b0 & 0x80 != 0
            let op = b0 & 0x0F
            let masked = b1 & 0x80 != 0
            var len = Int(b1 & 0x7F)
            var off = 2
            if len == 126 {
                guard buffer.count >= 4 else { return }
                len = Int(buffer[2]) << 8 | Int(buffer[3])
                off = 4
            } else if len == 127 {
                guard buffer.count >= 10 else { return }
                var l: UInt64 = 0
                for i in 2..<10 { l = l << 8 | UInt64(buffer[i]) }
                guard l <= 4 * 1024 * 1024 else { close(); return }
                len = Int(l)
                off = 10
            }
            guard masked, len <= 4 * 1024 * 1024 else { close(); return }   // browsers always mask
            guard buffer.count >= off + 4 + len else { return }
            let m = [buffer[off], buffer[off + 1], buffer[off + 2], buffer[off + 3]]
            var payload = Array(buffer[(off + 4)..<(off + 4 + len)])
            for i in 0..<len { payload[i] ^= m[i & 3] }
            buffer.removeFirst(off + 4 + len)

            switch op {
            case 0x1, 0x2:
                if fin { deliver(op, payload) } else { fragOpcode = op; fragData = payload }
            case 0x0:
                fragData.append(contentsOf: payload)
                guard fragData.count <= 4 * 1024 * 1024 else { close(); return }
                if fin { deliver(fragOpcode, fragData); fragData = [] }
            case 0x8:
                sendFrame(opcode: 0x8, payload: Data())
                close()
            case 0x9:
                sendFrame(opcode: 0xA, payload: Data(payload))
            default:
                break
            }
        }
    }

    private func deliver(_ op: UInt8, _ payload: [UInt8]) {
        guard op == 0x1, let s = String(bytes: payload, encoding: .utf8) else { return }
        onText?(s)
    }

    func sendText(_ s: String) { sendFrame(opcode: 0x1, payload: Data(s.utf8)) }

    /// Binary frame whose first byte is `kind` (see PROTOCOL.md).
    func sendBinary(kind: UInt8, _ payload: Data) { sendFrame(opcode: 0x2, payload: payload, prefix: kind) }

    private func sendFrame(opcode: UInt8, payload: Data, prefix: UInt8? = nil) {
        guard !closed, isWS else { return }
        let n = payload.count + (prefix == nil ? 0 : 1)
        var out = Data(capacity: n + 10)
        out.append(0x80 | opcode)
        if n < 126 {
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(126)
            out.append(UInt8(n >> 8)); out.append(UInt8(n & 0xFF))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF)) }
        }
        if let prefix { out.append(prefix) }
        out.append(payload)
        let size = out.count
        pendingBytes += size
        conn.send(content: out, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.pendingBytes -= size
            if err != nil { self.close() }
        })
    }

    func close() {
        guard !closed else { return }
        conn.cancel()
        finish()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        let cb = onClose
        onClose = nil; onText = nil; onRequest = nil; onBytes = nil
        cb?()
    }
}

final class Server {
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: Connection] = [:]
    var handler: ((HTTPRequest, Connection) -> Void)?

    /// (Re)starts listening. `lan` false means only this Mac itself (and anything proxying to it) can connect.
    func start(port: UInt16, lan: Bool) {
        listener?.cancel()
        listener = nil
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        if !lan {
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        }
        do {
            let l = lan ? try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) : try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: log("listening on port \(port) (\(lan ? "Wi-Fi and this Mac" : "this Mac only"))")
                case .failed(let e):
                    // Usually the port is still held for a moment by a copy that is shutting down.
                    log("listener failed: \(e); trying again in 2 seconds")
                    netQ.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start(port: port, lan: lan) }
                default: break
                }
            }
            l.start(queue: netQ)
            listener = l
        } catch {
            log("could not listen on port \(port): \(error)")
        }
    }

    private func accept(_ c: NWConnection) {
        guard conns.count < 64 else { c.cancel(); return }
        let conn = Connection(c)
        let id = ObjectIdentifier(conn)
        conns[id] = conn
        conn.onRequest = { [weak self] req, conn in self?.handler?(req, conn) }
        conn.onClose = { [weak self] in self?.conns[id] = nil }
        conn.start()
    }

    /// Lets a WebSocket owner replace the close hook while the server still forgets the connection.
    func adopt(_ conn: Connection, onClose: @escaping () -> Void) {
        let id = ObjectIdentifier(conn)
        conn.onClose = { [weak self] in
            self?.conns[id] = nil
            onClose()
        }
    }
}
