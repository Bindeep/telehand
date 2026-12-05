import Foundation
import CryptoKit

/// Pairing codes and the phones that have paired. Lives on netQ.
final class Auth {
    private var tokenHashes: [String: String] = [:]   // sha256(token) -> phone name
    private(set) var code = ""
    private var failures = 0
    private var lockedUntil = Date.distantPast
    /// Pairing only works for a few minutes after the user chooses "Pair a phone" on the Mac.
    private(set) var openUntil = Date.distantPast
    private let file: URL
    var onChange: (() -> Void)?

    init() {
        let dir = Identity.supportDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        file = dir.appendingPathComponent("phones.json")
        if let data = try? Data(contentsOf: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            tokenHashes = obj
        }
        newCode()
    }

    var phoneCount: Int { tokenHashes.count }
    var pairingOpen: Bool { Date() < openUntil }

    func openPairing(minutes: Double = 5) {
        openUntil = Date().addingTimeInterval(minutes * 60)
        lockedUntil = .distantPast
        newCode()
    }

    func closePairing() {
        openUntil = .distantPast
        newCode()
    }

    private func newCode() {
        var g = SystemRandomNumberGenerator()
        code = String(format: "%06d", Int.random(in: 0...999_999, using: &g))
        failures = 0
        onChange?()
    }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sameText(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    enum PairResult { case ok(String), wrong, locked, closed }

    func pair(code given: String, name: String) -> PairResult {
        guard pairingOpen else { return .closed }
        if Date() < lockedUntil { return .locked }
        guard Auth.sameText(given, code) else {
            failures += 1
            if failures >= 5 {
                // Five wrong codes end this pairing window; the user has to open a new one on the Mac.
                openUntil = .distantPast
                newCode()
                return .locked
            }
            return .wrong
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        tokenHashes[Auth.hash(token)] = String(name.prefix(40))
        save()
        openUntil = .distantPast   // a window pairs one phone
        newCode()
        return .ok(token)
    }

    func valid(_ token: String?) -> Bool {
        guard let token, token.count == 64 else { return false }
        return tokenHashes[Auth.hash(token)] != nil
    }

    /// Forgets one phone, for "Forget this Mac" on the phone.
    func revoke(_ token: String?) {
        guard let token, tokenHashes.removeValue(forKey: Auth.hash(token)) != nil else { return }
        save()
        onChange?()
    }

    func forgetAll() {
        tokenHashes = [:]
        save()
        newCode()
    }

    private func save() {
        guard let data = try? JSONSerialization.data(withJSONObject: tokenHashes) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
