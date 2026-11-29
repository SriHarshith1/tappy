import Foundation

/// What a playbook says about the next step.
public enum PlaybookStep: Sendable, Equatable {
    /// Code knows the step: no model call.
    case act(MenuItem)
    /// Code narrows the choice to a few items (at most 4); the model picks one.
    case choose([MenuItem])
    /// The screen shows the request is done.
    case done
}

/// Code that knows the usual path through a kind of task. A playbook answers only when the screen fits its path;
/// otherwise it returns nil and the general menu takes over.
public protocol Playbook: Sendable {
    /// Whether this request is this playbook's kind of task. An owned task is "done" only when the playbook says so,
    /// and when the playbook has no step for a screen, recovery runs instead of the general menu.
    func owns(_ request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog) -> Bool
    func next(_ request: ParsedRequest, screen: ScreenSnapshot, progress: [String], catalog: Catalog) -> PlaybookStep?
}

extension Array where Element == any Playbook {
    func owner(of request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog) -> (any Playbook)? {
        first { $0.owns(request, screen: screen, catalog: catalog) }
    }
}

public enum Playbooks {
    public static let standard: [any Playbook] = [OpenAppPlaybook(), PlayMediaPlaybook(), WebSearchPlaybook()]

    /// Mac browsers: a web app ("youtube.web") is in front when one of these is.
    public static let browsers: Set<String> = ["com.apple.Safari", "com.apple.mobilesafari", "com.google.Chrome", "net.imput.helium", "company.thebrowser.Browser",
                                               "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac", "com.operasoftware.Opera"]

    /// Whether the app is in front; for a web app, whether a browser is.
    public static func isInApp(_ screen: ScreenSnapshot, _ appID: String) -> Bool {
        screen.bundleID == appID || (appID.hasSuffix(".web") && browsers.contains(screen.bundleID))
    }
}

/// "open settings": open the app, then done when it is in front.
public struct OpenAppPlaybook: Playbook {
    public init() {}
    static let verbs: Set<String> = ["open", "launch", "start"]

    public func owns(_ request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog) -> Bool {
        guard let app = request.app else { return false }
        return request.query == nil && !request.words.isDisjoint(with: Self.verbs) && app.bundleID != "com.apple.springboard"
    }

    public func next(_ request: ParsedRequest, screen: ScreenSnapshot, progress: [String], catalog: Catalog) -> PlaybookStep? {
        guard owns(request, screen: screen, catalog: catalog), let app = request.app else { return nil }
        if Playbooks.isInApp(screen, app.bundleID) { return .done }
        return .act(ActionMenu.item("open_\(app.bundleID)", "Open \(app.name).", .openApp(bundleID: app.bundleID),
                                    "open \(app.name)", .openApp(bundleID: app.bundleID), 100))
    }
}

/// "play telugu songs on spotify": search link → pick a result → tap Play → done when something plays.
public struct PlayMediaPlaybook: Playbook {
    public init() {}
    static let verbs: Set<String> = ["play", "listen", "watch"]
    /// Media apps and their search links.
    static let links = ["com.spotify.client": "spotify_search", "com.google.ios.youtube": "youtube_search", "com.apple.Music": "music_search",
                        "youtube.web": "youtube_web"]

    /// The media app this request is for: the named one, or the media app in front.
    func app(for request: ParsedRequest, screen: ScreenSnapshot) -> String? {
        let appID = request.app?.bundleID ?? (Self.links[screen.bundleID] != nil ? screen.bundleID : nil)
        return appID.flatMap { Self.links[$0] != nil ? $0 : nil }
    }

    public func owns(_ request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog) -> Bool {
        !request.words.isDisjoint(with: Self.verbs) && request.query != nil && app(for: request, screen: screen) != nil
    }

    public func next(_ request: ParsedRequest, screen: ScreenSnapshot, progress: [String], catalog: Catalog) -> PlaybookStep? {
        guard owns(request, screen: screen, catalog: catalog), let query = request.query,
              let appID = app(for: request, screen: screen), let linkID = Self.links[appID],
              let link = catalog.links.first(where: { $0.id == linkID }), let url = link.url(value: query) else { return nil }

        let inApp = Playbooks.isInApp(screen, appID)
        let search = ActionMenu.linkItem(link, url, query, catalog, score: 100)
        // Searched, and the app was not reopened since (recovery may restart the app at its start screen).
        let appName = catalog.apps.first { $0.bundleID == appID }?.name ?? appID
        let searched = progress.lastIndex(where: { $0 == search.summary })
            .map { i in !progress[(i + 1)...].contains("open \(appName)") } ?? false
        // Done only after Tappy's own search for this task: a Pause button from something already playing (a browser's
        // media control, another tab) proves nothing. On the web the page must also be a video page.
        let onVideoPage = !appID.hasSuffix(".web") || screen.elements.contains { $0.value.contains("/watch") || $0.label.contains("/watch") }
        if inApp && searched && onVideoPage && Self.isPlaying(screen) { return .done }
        guard inApp, searched else { return searched ? nil : .act(search) }

        let offered = screen.elements.filter(SafetyPolicy.isOffered)
        // A page with a Play (or Shuffle) button is the chosen playlist, album or video: start it.
        if let play = offered.first(where: { $0.role == .button && ["play", "shuffle play", "shuffle"].contains($0.label.lowercased()) }) {
            return .act(ActionMenu.item("\(play.id)_tap", "Tap the button “\(play.label)”.", .tap(elementID: play.id),
                                        "tap “\(play.label)”", .tap(ElementMatch(play)), 100))
        }
        // A results list: the model picks among the few results that share the most words with the request.
        let words = Set(query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        // Results already opened (a dead end we came back from) are not offered again.
        let fresh = offered.filter { !$0.label.isEmpty && !progress.contains("tap “\($0.label)”") }
        var results = fresh.filter { $0.role == .cell }
        if results.isEmpty && appID.hasSuffix(".web") {
            // Web results are links: keep titles that share a word with the request (not menus or channel names).
            results = fresh.filter { $0.role == .link && $0.label.count >= 12 && Self.overlap($0.label, words) > 0 }
        }
        guard !results.isEmpty else { return nil }
        let ranked = results.enumerated().sorted { a, b in
            let (sa, sb) = (Self.overlap(a.element.label, words), Self.overlap(b.element.label, words))
            return sa != sb ? sa > sb : a.offset < b.offset
        }.prefix(4).map(\.element)
        return .choose(ranked.map { cell in
            ActionMenu.item("\(cell.id)_tap", "Open the result “\(cell.label)”.", .tap(elementID: cell.id),
                            "tap “\(cell.label)”", .tap(ElementMatch(cell)), 100)
        })
    }

    static func overlap(_ label: String, _ words: Set<String>) -> Int {
        Set(label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)).intersection(words).count
    }

    /// A visible Pause button or "Now playing" text.
    static func isPlaying(_ screen: ScreenSnapshot) -> Bool {
        screen.elements.contains { element in
            guard element.visible else { return false }
            let label = element.label.lowercased()
            // "Pause", or the YouTube player's "Pause (k)".
            return (element.role == .button && label.hasPrefix("pause")) || label.hasPrefix("now playing")
        }
    }
}

/// "search the web for trains to mumbai": open the web search; done when a browser shows it. No model needed.
public struct WebSearchPlaybook: Playbook {
    public init() {}
    static let leads: [[String]] = [["search", "the", "web", "for"], ["search", "online", "for"], ["google"], ["look", "up"]]

    /// The words to search for, when the request starts with a web-search lead.
    static func query(_ request: String) -> String? {
        let words = request.split(whereSeparator: \.isWhitespace).map(String.init)
        let lower = words.map { $0.lowercased() }
        for lead in leads where lower.count > lead.count && Array(lower.prefix(lead.count)) == lead {
            return words.dropFirst(lead.count).joined(separator: " ")
        }
        return nil
    }

    public func owns(_ request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog) -> Bool {
        Self.query(request.text) != nil && catalog.links.contains { $0.id == "web_search" }
    }

    public func next(_ request: ParsedRequest, screen: ScreenSnapshot, progress: [String], catalog: Catalog) -> PlaybookStep? {
        guard let query = Self.query(request.text), let link = catalog.links.first(where: { $0.id == "web_search" }),
              let url = link.url(value: query) else { return nil }
        let search = ActionMenu.linkItem(link, url, query, catalog, score: 100)
        if progress.contains(search.summary) { return Playbooks.browsers.contains(screen.bundleID) ? .done : nil }
        return .act(search)
    }
}
