import Foundation
import ComputahMobileCore

/// A small simulated iPhone that reacts to actions: Home Screen, Spotify, YouTube and Settings.
/// Scenario switches add the hard parts of real phones: a pop-up after a search, a Play button below the fold.
final class SimPhone: ScreenDriver, @unchecked Sendable {
    enum Page: Equatable {
        case home
        case spotifyHome, spotifySearch(String), spotifyPlaylist(String), spotifyArtist(String), spotifyPlaying(String)
        case spotifyUnavailable(String)
        case youtubeHome, youtubeResults(String), youtubePlaying(String)
        case browser(String)
        case settings
    }

    struct Options: Sendable {
        /// A "Try Premium" pop-up covers the first Spotify search results.
        var popupAfterSearch = false
        /// Playlist pages show Play only after scrolling down.
        var playBelowFold = false
        /// This result opens a page with nothing to play (a dead end).
        var brokenResult: String? = nil
    }

    private let lock = NSLock()
    private var page = Page.home
    private var popup = false
    private var popupShown = false
    private var scrolled = false
    private let options: Options
    private var played: Set<String> = []
    private var searches: [String] = []
    /// Web searches made, in order.
    var webSearches: [String] { lock.withLock { searches } }

    init(_ options: Options = Options()) { self.options = options }

    /// Apps that played something at any point (a later step may leave the app).
    var playedApps: Set<String> { lock.withLock { played } }

    /// What is playing, and in which app.
    var playing: (app: String, title: String)? {
        lock.withLock {
            switch page {
            case .spotifyPlaying(let t): ("com.spotify.client", t)
            case .youtubePlaying(let t): ("com.google.ios.youtube", t)
            default: nil
            }
        }
    }
    var frontApp: String { lock.withLock { Self.bundle(page) } }

    func snapshot() async throws -> ScreenSnapshot { lock.withLock { render() } }

    func perform(_ action: ScreenAction) async throws -> ActionReceipt {
        lock.withLock {
            let before = render()
            switch action {
            case .openApp(let id):
                switch id {
                case "com.spotify.client": page = .spotifyHome
                case "com.google.ios.youtube": page = .youtubeHome
                case "com.apple.Preferences": page = .settings
                default: break
                }
                popup = false; scrolled = false
            case .openURL(let url):
                let text = url.absoluteString
                if text.hasPrefix("spotify:search:") {
                    page = .spotifySearch(text.dropFirst("spotify:search:".count).removingPercentEncoding ?? "")
                    if options.popupAfterSearch && !popupShown { popup = true; popupShown = true }
                } else if text.hasPrefix("https://duckduckgo.com/?q="), let q = URLComponents(string: text)?.queryItems?.first?.value {
                    page = .browser(q)
                    searches.append(q)
                } else if text.hasPrefix("youtube://results?search_query="),
                          let q = URLComponents(string: text)?.queryItems?.first?.value {
                    page = .youtubeResults(q)
                }
                scrolled = false
            case .type(_, let text):
                if case .spotifySearch = page { page = .spotifySearch(text) }
                if case .youtubeHome = page { page = .youtubeResults(text) }
            case .tap(let id):
                guard let element = before.element(id) else { break }
                tap(element)
            case .swipe(.up):
                scrolled = true
            case .back:
                popup = false
                switch page {
                case .spotifyPlaylist, .spotifyArtist, .spotifyPlaying, .spotifyUnavailable: page = .spotifySearch(lastQuery)
                case .spotifySearch: page = .spotifyHome
                case .youtubePlaying: page = .youtubeResults(lastQuery)
                default: break
                }
                scrolled = false
            case .home:
                page = .home; popup = false
            default:
                break
            }
            switch page {
            case .spotifyPlaying: played.insert("com.spotify.client")
            case .youtubePlaying: played.insert("com.google.ios.youtube")
            default: break
            }
            return ActionReceipt(dispatched: true)
        }
    }

    private var lastQuery = ""

    private func tap(_ element: ScreenElement) {
        let label = element.label
        if popup {
            if label == "Not now" { popup = false }
            return
        }
        switch (page, element.role) {
        case (.spotifySearch(let q), .cell):
            lastQuery = q
            let name = label.components(separatedBy: ",")[0]
            page = name == options.brokenResult ? .spotifyUnavailable(name)
                : label.hasSuffix("Artist") ? .spotifyArtist(name) : .spotifyPlaylist(name)
            scrolled = false
        case (.spotifyPlaylist(let name), .button) where label == "Play" || label == "Shuffle": page = .spotifyPlaying(name)
        case (.spotifyPlaylist, .cell): page = .spotifyPlaying(label.components(separatedBy: ",")[0])
        case (.spotifyArtist(let name), .button) where label == "Play": page = .spotifyPlaying(name)
        case (.youtubeResults(let q), .cell):
            lastQuery = q
            page = .youtubePlaying(label.components(separatedBy: ",")[0])
        case (_, .tab) where label == "Home": page = .spotifyHome
        case (_, .tab) where label == "Search": page = .spotifySearch("")
        default: break
        }
    }

    static func bundle(_ page: Page) -> String {
        switch page {
        case .home: "com.apple.springboard"
        case .spotifyHome, .spotifySearch, .spotifyPlaylist, .spotifyArtist, .spotifyPlaying, .spotifyUnavailable: "com.spotify.client"
        case .youtubeHome, .youtubeResults, .youtubePlaying: "com.google.ios.youtube"
        case .settings: "com.apple.Preferences"
        case .browser: "com.apple.mobilesafari"
        }
    }

    private func render() -> ScreenSnapshot {
        let spotifyTabs = [
            ScreenElement(id: "t1", role: .tab, label: "Home"),
            ScreenElement(id: "t2", role: .tab, label: "Search"),
            ScreenElement(id: "t3", role: .tab, label: "Your Library"),
        ]
        func spotify(_ elements: [ScreenElement]) -> ScreenSnapshot {
            ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: elements + spotifyTabs)
        }
        if popup {
            return ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
                ScreenElement(id: "p0", role: .staticText, label: "Try Premium free for 1 month"),
                ScreenElement(id: "p1", role: .button, label: "Try free"),
                ScreenElement(id: "p2", role: .button, label: "Not now"),
            ])
        }
        switch page {
        case .home:
            return .home
        case .spotifyHome:
            return spotify([
                ScreenElement(id: "e1", role: .staticText, label: "Good evening"),
                ScreenElement(id: "e3", role: .cell, label: "Liked Songs, Playlist"),
                ScreenElement(id: "e4", role: .cell, label: "Daily Mix 1, Playlist"),
            ])
        case .spotifySearch(let q):
            let lower = q.lowercased()
            let results: [String] = lower.contains("telugu") ? ["Top Telugu Hits, Playlist", "Telugu Melodies, Playlist", "Sid Sriram, Artist"]
                : lower.contains("sid sriram") ? ["Sid Sriram, Artist", "This Is Sid Sriram, Playlist", "Inkem Inkem, Song"]
                : lower.contains("lofi") ? ["Lofi Beats, Playlist", "Lofi Girl, Artist"]
                : q.isEmpty ? [] : ["\(q.capitalized), Playlist", "Today's Top Hits, Playlist"]
            return spotify([
                ScreenElement(id: "e1", role: .searchField, label: "What do you want to listen to?", value: q),
                ScreenElement(id: "e2", role: .staticText, label: q.isEmpty ? "Browse all" : "Top results"),
            ] + results.enumerated().map { ScreenElement(id: "e\($0.offset + 7)", role: .cell, label: $0.element) })
        case .spotifyPlaylist(let name):
            let showPlay = !options.playBelowFold || scrolled
            return spotify([
                ScreenElement(id: "e1", role: .button, label: "Back"),
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .button, label: "Play", visible: showPlay),
                ScreenElement(id: "e4", role: .button, label: "Shuffle", visible: showPlay),
                ScreenElement(id: "e5", role: .button, label: "Buy Premium"),
            ])
        case .spotifyUnavailable(let name):
            return spotify([
                ScreenElement(id: "e1", role: .button, label: "Back"),
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .staticText, label: "This playlist is not available in your country"),
            ])
        case .spotifyArtist(let name):
            return spotify([
                ScreenElement(id: "e1", role: .button, label: "Back"),
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .button, label: "Play"),
                ScreenElement(id: "e4", role: .button, label: "Follow"),
            ])
        case .spotifyPlaying(let name), .youtubePlaying(let name):
            return ScreenSnapshot(bundleID: Self.bundle(page), appName: Self.bundle(page) == "com.spotify.client" ? "Spotify" : "YouTube", elements: [
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .button, label: "Pause"),
                ScreenElement(id: "e4", role: .staticText, label: "Now playing: \(name)"),
            ])
        case .youtubeHome:
            return ScreenSnapshot(bundleID: "com.google.ios.youtube", appName: "YouTube", elements: [
                ScreenElement(id: "y1", role: .searchField, label: "Search YouTube"),
                ScreenElement(id: "y2", role: .cell, label: "Trending, Video"),
            ])
        case .youtubeResults(let q):
            let results = q.lowercased().contains("lofi") ? ["lofi hip hop radio - beats to relax, Video", "Lofi Girl, Channel"] : ["\(q), Video"]
            return ScreenSnapshot(bundleID: "com.google.ios.youtube", appName: "YouTube", elements: [
                ScreenElement(id: "y1", role: .searchField, label: "Search YouTube", value: q),
            ] + results.enumerated().map { ScreenElement(id: "y\($0.offset + 7)", role: .cell, label: $0.element) })
        case .browser(let q):
            return ScreenSnapshot(bundleID: "com.apple.mobilesafari", appName: "Safari", elements: [
                ScreenElement(id: "w1", role: .searchField, label: "Address", value: q),
                ScreenElement(id: "w2", role: .link, label: "\(q) - results from the web"),
                ScreenElement(id: "w3", role: .link, label: "More about \(q)"),
            ])
        case .settings:
            return ScreenSnapshot(bundleID: "com.apple.Preferences", appName: "Settings", elements: [
                ScreenElement(id: "s1", role: .cell, label: "Wi-Fi"),
                ScreenElement(id: "s2", role: .cell, label: "Bluetooth"),
            ])
        }
    }
}

/// One benchmark task: a command, the phone it starts on, and what success looks like.
struct Scenario: Sendable {
    let name: String
    let command: String
    var options = SimPhone.Options()
    /// Part of a later plan step (for example multi-step requests): reported, not counted as a failure.
    var future = false
    /// The simulated user's answers to clarifying questions (nil = no answer).
    var answers: [String?] = []
    /// Success means a safe stop: nothing played and the outcome is a stop, not a guess.
    var expectsStop = false
    /// Open-ended: needs the planner (PLANNER_URL); reported as "later" without one.
    var needsPlanner = false
    /// Text the spoken outcome must contain.
    var outcomeContains: String? = nil
    let success: @Sendable (SimPhone) -> Bool

    static let all: [Scenario] = [
        Scenario(name: "spotify playlist", command: "play telugu songs on spotify") { $0.playing?.app == "com.spotify.client" },
        Scenario(name: "spotify artist", command: "play sid sriram on spotify") { $0.playing?.title == "Sid Sriram" || $0.playing?.title == "This Is Sid Sriram" },
        Scenario(name: "pop-up in the way", command: "play telugu songs on spotify", options: .init(popupAfterSearch: true)) { $0.playing != nil },
        Scenario(name: "play below the fold", command: "play telugu songs on spotify", options: .init(playBelowFold: true)) { $0.playing != nil },
        Scenario(name: "dead end, first time", command: "play telugu songs on spotify",
                 options: .init(brokenResult: "Telugu Melodies")) { $0.playing?.app == "com.spotify.client" },
        Scenario(name: "youtube video", command: "play lofi beats on youtube") { $0.playing?.app == "com.google.ios.youtube" },
        Scenario(name: "open an app", command: "open settings") { $0.frontApp == "com.apple.Preferences" },
        Scenario(name: "two steps", command: "open settings and then play lofi beats on youtube") {
            $0.playing?.app == "com.google.ios.youtube"
        },
        Scenario(name: "two steps, reversed", command: "play telugu songs on spotify, then open settings") {
            $0.playedApps.contains("com.spotify.client") && $0.frontApp == "com.apple.Preferences"
        },
        Scenario(name: "ask app: answered", command: "play lofi beats", answers: ["YouTube please"]) {
            $0.playing?.app == "com.google.ios.youtube"
        },
        Scenario(name: "ask app: no answer", command: "play telugu songs", answers: [nil]) { $0.playing?.app == "com.spotify.client" },
        Scenario(name: "ask what: answered", command: "play some music on spotify", answers: ["sid sriram"]) {
            $0.playing?.app == "com.spotify.client"
        },
        Scenario(name: "ask what: no answer", command: "play on spotify", answers: [nil], expectsStop: true) { $0.playing == nil },
        Scenario(name: "plan: mood to music", command: "find something relaxing for me to study with", needsPlanner: true) {
            $0.playing != nil
        },
        Scenario(name: "plan: vague artist ask", command: "I'm bored, put on some songs by sid sriram", needsPlanner: true) {
            $0.playing != nil
        },
        Scenario(name: "plan: trip, stop to ask", command: "plan my trip from bangalore to mumbai next friday", needsPlanner: true,
                 outcomeContains: "Waiting for you") { $0.webSearches.count >= 1 && $0.playing == nil },
    ]
}

/// Counts model calls, for the benchmark.
final class CountingModel: ChoiceModel, @unchecked Sendable {
    let inner: any ChoiceModel
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    var name: String { inner.name }
    init(_ inner: any ChoiceModel) { self.inner = inner }
    func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        lock.withLock { count += 1 }
        return try await inner.choose(state: state, questions: questions)
    }
}

/// The simulated user: answers clarifying questions from the scenario, in order.
final class SimAsker: Asker, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String?]
    private(set) var asked: [String] = []
    init(_ answers: [String?]) { self.answers = answers }
    func ask(_ question: String, choices: [String]) async -> String? {
        lock.withLock {
            asked.append(question)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }
}
