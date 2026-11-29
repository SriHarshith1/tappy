import Foundation
import Security

/// The token Hands and the Computah app share, stored in their common App Group container.
/// Hands creates it on first start; the app and Siri intents read it.
public enum Pairing {
    public static let appGroup = "group.computah.mobile"

    /// The shared container, or a temporary folder when the App Group is missing (simulator without signing).
    public static var container: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.temporaryDirectory.appending(path: "computah")
    }

    static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appending(path: "hands-token")
    }

    public static func readToken() -> String? {
        guard let file, let token = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 16 ? trimmed : nil
    }

    /// Returns the existing token or creates one.
    public static func ensureToken() throws -> String {
        if let token = readToken() { return token }
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        guard let file else { throw CocoaError(.fileNoSuchFile) }
        try Data(token.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return token
    }
}
