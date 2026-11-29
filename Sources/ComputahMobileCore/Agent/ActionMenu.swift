import Foundation

/// What code can read from a request with no model: the app it names and the words to search or type.
/// "play telugu songs on spotify" → app Spotify, query "telugu songs".
public struct ParsedRequest: Sendable, Equatable {
    /// The request as given.
    public let text: String
    public let app: AppEntry?
    public let query: String?
    /// Normalized words of the request, for ranking menu items.
    public let words: Set<String>

    /// Lead-in phrases removed whole ("i want to play x" → "x"); single words like "I" or "a" may start a title.
    static let leadIns: [[String]] = [["i", "want", "to"], ["i'd", "like", "to"], ["i", "would", "like", "to"], ["can", "you"],
                                      ["could", "you"], ["would", "you"], ["please"], ["hey", "tappy"], ["hey"], ["tappy"]]
    /// Command verbs at the start, and the word that may follow one ("search for", "listen to", "look up").
    static let verbs: Set<String> = ["play", "search", "find", "look", "open", "launch", "start", "show", "watch", "listen", "type",
                                     "write", "put", "add", "go", "pull"]
    static let afterVerb: Set<String> = ["for", "to", "up", "me"]
    /// Words left dangling at the end once the app name is removed ("… on spotify" → "… on").
    static let trailing: Set<String> = ["on", "in", "using", "with", "via", "into", "app", "please", "now"]

    static func normalize(_ word: Substring) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }

    public init(_ request: String, catalog: Catalog) {
        text = request
        let raw = request.split(whereSeparator: \.isWhitespace)
        var pairs = raw.map { (word: Self.normalize($0), original: String($0)) }.filter { !$0.word.isEmpty }
        words = Set(pairs.map(\.word))

        // The app name or alias that appears as consecutive words. A name after "on", "in", "using", "with", "via", "open"
        // or "launch" wins ("play some music on youtube" → YouTube, not Apple Music); then the longer name.
        let markers: Set<String> = ["on", "in", "using", "with", "via", "open", "launch"]
        var best: (app: AppEntry, start: Int, length: Int, score: Int)?
        for app in catalog.apps {
            for name in [app.name] + app.aliases {
                let target = name.split(whereSeparator: \.isWhitespace).map(Self.normalize)
                guard !target.isEmpty, target.count <= pairs.count else { continue }
                for start in 0...(pairs.count - target.count) where pairs[start..<start + target.count].map(\.word) == target {
                    let marked = start > 0 && markers.contains(pairs[start - 1].word)
                    let score = (marked ? 10 : 0) + target.count
                    if best == nil || score > best!.score { best = (app, start, target.count, score) }
                }
            }
        }
        app = best?.app
        if let best { pairs.removeSubrange(best.start..<best.start + best.length) }

        var stripping = true
        while stripping {
            stripping = false
            for phrase in Self.leadIns where pairs.count >= phrase.count && Array(pairs.prefix(phrase.count).map(\.word)) == phrase {
                pairs.removeFirst(phrase.count)
                stripping = true
                break
            }
        }
        while let first = pairs.first, Self.verbs.contains(first.word) {
            pairs.removeFirst()
            while let next = pairs.first, Self.afterVerb.contains(next.word) { pairs.removeFirst() }
        }
        while let last = pairs.last, Self.trailing.contains(last.word) { pairs.removeLast() }
        let text = Recipe.unquote(pairs.map(\.original).joined(separator: " "))
        query = text.isEmpty ? nil : text
    }
}

/// One concrete next step the model may pick.
public struct MenuItem: Sendable, Equatable {
    public let id: String
    /// What the model reads, e.g. "Search Spotify for “telugu songs”."
    public let text: String
    /// nil for "done".
    public let action: ScreenAction?
    public let summary: String
    public let recorded: RecipeStep?
    let score: Int
}

/// Builds the menu of next steps in code. The model only picks one item; it never plans or extracts text.
public enum ActionMenu {
    public static let doneID = "done"

    public static func build(_ request: ParsedRequest, screen: ScreenSnapshot, catalog: Catalog, progress: [String],
                             limit: Int = 12, maxElements: Int = 160) -> [MenuItem] {
        var items: [MenuItem] = []
        let inFront = screen.bundleID

        // Apps and links the request names.
        if let app = request.app {
            if app.bundleID == "com.apple.springboard" {
                if inFront != app.bundleID { items.append(item("home", "Go to the Home Screen.", .home, "go to the Home Screen", .home, 50)) }
            } else if inFront != app.bundleID {
                items.append(item("open_\(app.bundleID)", "Open \(app.name).", .openApp(bundleID: app.bundleID),
                                  "open \(app.name)", .openApp(bundleID: app.bundleID), 50))
            }
            if let query = request.query {
                for link in catalog.links where link.appID == app.bundleID && link.takesValue {
                    guard let url = link.url(value: query) else { continue }
                    items.append(linkItem(link, url, query, catalog, score: inFront == app.bundleID ? 25 : 60))
                }
            }
        } else if let query = request.query {
            // No app named: search in the app in front if it has a link, else offer a web search last.
            for link in catalog.links where link.takesValue && (link.appID == inFront || link.id == "web_search") {
                guard let url = link.url(value: query) else { continue }
                items.append(linkItem(link, url, query, catalog, score: link.appID == inFront ? 25 : 5))
            }
        }

        // What is on the screen. Search controls rank high only until the search words have been used.
        let searched = request.query.map { query in progress.contains { $0.contains("“\(query)”") } } ?? true
        for element in screen.elements.prefix(maxElements) where SafetyPolicy.isOffered(element) && element.role != .staticText {
            let label = element.label
            let labelWords = Set(label.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { $0.lowercased() }.filter { $0.count > 2 })
            let overlap = labelWords.intersection(request.words).count
            let searchy = labelWords.contains("search") && !searched
            let name = AgentLoop.name(element)
            let match = ElementMatch(element)
            if element.acceptsText {
                if let query = request.query, element.value != query {
                    items.append(item("\(element.id)_type", "Type “\(query)” into the \(element.role.rawValue) \(name).",
                                      .type(elementID: element.id, text: query), "type “\(query)” into \(name)",
                                      .type(match, .literal(query)), 45 + (searchy ? 10 : 0)))
                }
                if !element.value.isEmpty {
                    // Typed but not sent yet: Return is the next step. After a search link the results already show.
                    let ready = !searched || progress.last?.hasPrefix("type ") == true
                        ? (request.query.map { element.value.localizedCaseInsensitiveContains($0) } ?? false) : false
                    items.append(item("\(element.id)_submit", "Press Return in the \(element.role.rawValue) \(name) (it holds “\(element.value.prefix(40))”).",
                                      .submit(elementID: element.id), "press Return in \(name)", .submit(match), ready ? 55 : 15))
                }
            } else {
                var text = "Tap the \(element.role.rawValue) \(name)"
                if element.selected { text += " (selected)" }
                items.append(item("\(element.id)_tap", text + ".", .tap(elementID: element.id), "tap \(name)", .tap(match),
                                  20 + 10 * overlap + (searchy ? 15 : 0)))
            }
        }

        items.append(item("swipe_up", "Scroll down to see more.", .swipe(.up), "scroll down", .swipe(.up), 3))
        items.append(item("swipe_down", "Scroll up.", .swipe(.down), "scroll up", .swipe(.down), 2))
        if inFront != "com.apple.springboard" { items.append(item("back", "Go back one screen.", .back, "go back", .back, 4)) }

        // A step that already ran is never offered again: small models repeat the last thing that worked.
        let done = Set(progress.map { $0.replacingOccurrences(of: " (no visible effect)", with: "") })
        items.removeAll { done.contains($0.summary) }

        // Highest score first; ties keep screen order. "Done" is always offered once something has happened.
        var menu = Array(items.enumerated().sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }
            .map(\.element).prefix(limit))
        if !progress.isEmpty {
            menu.append(MenuItem(id: doneID, text: "The request is already done.", action: nil, summary: "done", recorded: nil, score: 0))
        }
        return menu
    }

    static func item(_ id: String, _ text: String, _ action: ScreenAction, _ summary: String, _ recorded: RecipeStep, _ score: Int) -> MenuItem {
        MenuItem(id: id, text: text, action: action, summary: summary, recorded: recorded, score: score)
    }

    static func linkItem(_ link: LinkTemplate, _ url: URL, _ query: String, _ catalog: Catalog, score: Int) -> MenuItem {
        let appName = catalog.apps.first { $0.bundleID == link.appID }?.name ?? link.id
        let verb = link.id == "maps_directions" ? "Get directions in \(appName) to" : link.id == "sms_compose" ? "Start a text in \(appName) saying"
            : link.id == "run_shortcut" ? "Run the Shortcut named" : "Search \(appName) for"
        return MenuItem(id: "link_\(link.id)", text: "\(verb) “\(query)”.", action: .openURL(url), summary: "open \(link.id) for “\(query)”",
                        recorded: .openLink(id: link.id, value: .literal(query)), score: score)
    }
}
