import AppIntents
import ComputahMobileCore
import ComputahMobileKit

/// "Hey Siri, ask Tappy" → Siri asks "What should I do?" → the words go to Hands.
/// Runs without opening the app, so the current app stays in front for Hands to drive.
struct AskTappyIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Tappy"
    static let description = IntentDescription("Tell Tappy to do something on your iPhone.")
    static let openAppWhenRun = false

    @Parameter(title: "Request", requestValueDialog: "What should I do?")
    var request: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            _ = try await SettingsStore.connectedClient().run(request)
            return .result(dialog: "On it.")
        } catch {
            return .result(dialog: IntentDialog(stringLiteral: error.localizedDescription))
        }
    }
}

struct ConfirmTappyIntent: AppIntent {
    static let title: LocalizedStringResource = "Approve Tappy's action"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let token = SettingsStore.token else { throw SettingsStore.HandsUnavailable() }
        do {
            _ = try await HandsClient(token: token).confirm(true)
            return .result(dialog: "Okay.")
        } catch {
            return .result(dialog: "There's nothing waiting for a yes.")
        }
    }
}

struct StopTappyIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Tappy"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let token = SettingsStore.token else { throw SettingsStore.HandsUnavailable() }
        _ = try await HandsClient(token: token).cancel()
        return .result(dialog: "Stopped.")
    }
}

struct TappyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskTappyIntent(), phrases: ["Ask \(.applicationName)", "\(.applicationName) do something"],
                    shortTitle: "Ask Tappy", systemImageName: "hand.tap")
        AppShortcut(intent: ConfirmTappyIntent(), phrases: ["\(.applicationName) yes", "\(.applicationName) go ahead"],
                    shortTitle: "Approve", systemImageName: "checkmark.circle")
        AppShortcut(intent: StopTappyIntent(), phrases: ["\(.applicationName) stop", "Stop \(.applicationName)"],
                    shortTitle: "Stop", systemImageName: "stop.circle")
    }
}
