import Foundation
import Security

/// Everything that names this copy of the app. It all comes from the app's Info.plist, which
/// build.sh fills in from scripts/config.sh. Two copies built with different names therefore share
/// nothing: not the folder, the port, the login item, or the paired phones.
enum Identity {
    /// The app's name, as shown in menus and messages, and used for its folders and log files.
    static let name: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Telehand"

    /// The bundle identifier. It is also the name of the login item that keeps the app running.
    static let bundleID: String = Bundle.main.bundleIdentifier ?? "local.telehand.helper"

    /// The port the helper listens on, on this Mac only.
    static let port: UInt16 = {
        let n = (Bundle.main.object(forInfoDictionaryKey: "HelperPort") as? NSNumber)?.intValue ?? 8377
        return (1024...65535).contains(n) ? UInt16(n) : 8377
    }()

    /// ~/Library/Application Support/<name>: phone app files, the agent, the chat, paired phones.
    static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(name, isDirectory: true)
    }

    /// The keychain entry that holds an Anthropic API key for this copy, if one was stored with
    /// scripts/set-api-key.sh. scripts/config.sh derives the same name.
    static var keyService: String { "\(bundleID).anthropic-api-key" }

    /// True when an API key has been stored for this copy. Only asks whether the entry exists:
    /// the helper never reads the key itself, so macOS never has to ask anyone for permission.
    static var hasAPIKey: Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// True for the copy that the login item started. The switches meant for testing and for
    /// working on the phone page (--print-code, --web, --port) are ignored there: the login item is
    /// a plain file, and whoever edited it must not be able to turn the guards off that way.
    static let startedAtLogin = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == bundleID

    /// ~/Library/Logs/<name><suffix>.log
    static func logFile(_ suffix: String = "") -> URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/\(name)\(suffix).log")
    }
}
