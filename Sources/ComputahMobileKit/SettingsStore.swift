import Foundation
import ComputahMobileCore

/// Model settings shared by the app and its Siri intents. The TypeSafe key lives in the Keychain.
public enum SettingsStore {
    static var defaults: UserDefaults { UserDefaults(suiteName: Pairing.appGroup) ?? .standard }

    public static func load() -> ModelSettings {
        let d = defaults
        return ModelSettings(primary: ModelSettings.Primary(rawValue: d.string(forKey: "primary") ?? "") ?? .kev,
                             jevKey: KeyStore.read(),
                             kevURL: d.string(forKey: "kevURL").flatMap(URL.init(string:)),
                             localFallback: d.object(forKey: "localFallback") as? Bool ?? true)
    }

    public static func save(_ settings: ModelSettings) {
        let d = defaults
        d.set(settings.primary.rawValue, forKey: "primary")
        d.set(settings.kevURL?.absoluteString, forKey: "kevURL")
        d.set(settings.localFallback, forKey: "localFallback")
        KeyStore.write(settings.jevKey ?? "")
    }

    /// Pairing token: the App Group file Hands wrote, or one pasted from the Hands console.
    public static var token: String? {
        get { Pairing.readToken() ?? defaults.string(forKey: "manualToken") }
        set { defaults.set(newValue, forKey: "manualToken") }
    }

    /// A Hands client with current settings pushed, ready to run.
    public static func connectedClient() async throws -> HandsClient {
        guard let token else { throw HandsUnavailable() }
        let client = HandsClient(token: token)
        _ = try await client.configure(load())
        return client
    }

    public struct HandsUnavailable: Error, LocalizedError {
        public init() {}
        public var errorDescription: String? { "Hands isn't paired. Start Hands from your Mac, then open Computah." }
    }
}
