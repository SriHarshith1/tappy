import Foundation

/// Asks the user to approve an action. Hands speaks the question; "Hey Siri, Tappy yes" answers it.
public protocol ConfirmationGate: Sendable {
    func confirm(_ summary: String) async -> Bool
}

public struct AlwaysDeny: ConfirmationGate {
    public init() {}
    public func confirm(_ summary: String) async -> Bool { false }
}

public enum SafetyPolicy {
    /// Words that mark an irreversible or outward-facing tap.
    static let riskyWords = ["buy", "pay", "purchase", "order", "checkout", "check out", "send", "post", "publish", "share",
                             "delete", "remove", "erase", "transfer", "subscribe", "book", "reserve", "confirm", "call", "request"]

    /// Elements never offered to the model.
    public static func isOffered(_ element: ScreenElement) -> Bool {
        element.role != .secureTextField && element.enabled && element.visible
    }

    public static func needsConfirmation(_ action: ScreenAction, on screen: ScreenSnapshot) -> Bool {
        switch action {
        case .openApp, .type, .swipe, .back, .home:
            return false
        case .openURL(let url):
            // Composing is safe; anything that runs user automation is not.
            return url.scheme?.lowercased() == "shortcuts"
        case .tap(let id):
            guard let element = screen.element(id) else { return true }
            // A label with no words ("", "↑") says nothing about what the tap does, so the user decides.
            guard element.label.contains(where: { $0.isLetter || $0.isNumber }) else { return true }
            return has(riskyWords, in: element.label)
        case .submit(let id):
            guard let element = screen.element(id) else { return true }
            // Return sends in chat, comment and mail fields, whatever their label says. Only a search box is known to be harmless.
            guard element.role == .searchField || has(["search"], in: element.label) else { return true }
            return has(riskyWords, in: element.label)
        }
    }

    /// Whole words only: "book" is not in "Bookmarks".
    private static func has(_ words: [String], in label: String) -> Bool {
        let label = label.lowercased()
        return words.contains { label.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
    }
}
