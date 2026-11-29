import Foundation

/// The recovery ladder: what code tries when a step had no effect or a playbook has no step for the screen.
/// Each rung is a plain action with no model call; whether it helped shows in the next decide (the playbook moves on,
/// or the ladder climbs). Order:
///   1. close a pop-up (only buttons whose words are safe to tap)
///   2. scroll to reveal hidden content
///   3. go back one screen
///   4. reopen the app at its start screen
/// Then it gives up, and the loop says where it got stuck.
public enum Recovery {
    /// Labels that only dismiss. "Cancel" is left out on purpose: in search bars it clears the search.
    static let dismissWords: Set<String> = ["not now", "no thanks", "no, thanks", "maybe later", "later", "skip", "close", "dismiss"]
    /// Recovery steps allowed in one attempt, so the ladder cannot loop.
    public static let maxSteps = 4

    public static func next(_ request: ParsedRequest, screen: ScreenSnapshot, progress: [String], catalog: Catalog) -> MenuItem? {
        let used = progress.filter(isRecovery).count
        guard used < maxSteps else { return nil }
        let last = progress.last.map { $0.replacingOccurrences(of: " (no visible effect)", with: "") }

        // 1. A pop-up in the way.
        if let close = screen.elements.first(where: { SafetyPolicy.isOffered($0) && $0.role == .button
                                                      && dismissWords.contains($0.label.lowercased()) }) {
            let summary = "tap “\(close.label)”"
            if summary != last {
                return ActionMenu.item("\(close.id)_tap", "Tap the button “\(close.label)”.", .tap(elementID: close.id), summary,
                                       .tap(ElementMatch(close)), 100)
            }
        }
        // 2. Content below the fold.
        if last != "scroll down" && last != "go back" {
            return ActionMenu.item("swipe_up", "Scroll down to see more.", .swipe(.up), "scroll down", .swipe(.up), 100)
        }
        // 3. One screen back.
        if screen.bundleID != "com.apple.springboard" && last != "go back" {
            return ActionMenu.item("back", "Go back one screen.", .back, "go back", .back, 100)
        }
        // 4. The app's start screen.
        let appID = request.app?.bundleID ?? screen.bundleID
        if appID != "com.apple.springboard", let app = catalog.apps.first(where: { $0.bundleID == appID }),
           last != "open \(app.name)" {
            return ActionMenu.item("open_\(appID)", "Open \(app.name).", .openApp(bundleID: appID), "open \(app.name)",
                                   .openApp(bundleID: appID), 100)
        }
        return nil
    }

    static func isRecovery(_ summary: String) -> Bool {
        let s = summary.replacingOccurrences(of: " (no visible effect)", with: "")
        return s == "scroll down" || s == "go back" || isDismiss(s)
    }

    /// A pop-up dismiss: temporary, so it never goes into a recipe.
    public static func isDismiss(_ summary: String) -> Bool {
        let s = summary.replacingOccurrences(of: " (no visible effect)", with: "").lowercased()
        return dismissWords.contains { s == "tap “\($0)”" }
    }
}
