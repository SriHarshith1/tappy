import Foundation
import ComputahMobileCore

/// Runs the real agent loop with a live decision model against a simulated iPhone, so Kev (or Jev) can be tried
/// without Xcode or a device.
///
///     KEV_URL=http://127.0.0.1:8009 swift run computah-sim "play telugu songs on spotify"
///     TYPESAFE_API_KEY=... swift run computah-sim "play telugu songs on spotify"

/// A small Spotify that reacts to actions: Home → search results → playlist → playing.
final class SimulatedPhone: ScreenDriver, @unchecked Sendable {
    enum Page { case home, spotifyHome, search(String), playlist(String), playing(String) }
    private let lock = NSLock()
    private var page = Page.home

    var isPlaying: Bool { lock.withLock { if case .playing = page { true } else { false } } }

    func snapshot() async throws -> ScreenSnapshot {
        lock.withLock { Self.render(page) }
    }

    func perform(_ action: ScreenAction) async throws -> ActionReceipt {
        lock.withLock {
            let before = Self.render(page)
            switch action {
            case .openApp(let bundleID) where bundleID == "com.spotify.client":
                page = .spotifyHome
            case .openURL(let url) where url.scheme == "spotify":
                let query = url.absoluteString.components(separatedBy: "spotify:search:").last?.removingPercentEncoding ?? ""
                page = .search(query)
            case .type("e1", let text):
                page = .search(text)
            case .tap(let id):
                guard let element = before.element(id) else { break }
                switch (page, element.role) {
                case (.spotifyHome, _) where id == "e2": page = .search("")
                case (.search, .cell): page = .playlist(element.label.components(separatedBy: ",")[0])
                case (.playlist(let name), _) where element.label == "Play" || element.label == "Shuffle": page = .playing(name)
                default: break
                }
            case .back:
                switch page {
                case .playlist, .playing: page = .search("telugu songs")
                case .search: page = .spotifyHome
                default: break
                }
            case .home:
                page = .home
            default:
                break
            }
            return ActionReceipt(dispatched: true)
        }
    }

    static func render(_ page: Page) -> ScreenSnapshot {
        let spotify = { (elements: [ScreenElement]) in
            ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: elements + [
                ScreenElement(id: "t1", role: .tab, label: "Home"),
                ScreenElement(id: "t2", role: .tab, label: "Search"),
                ScreenElement(id: "t3", role: .tab, label: "Your Library"),
            ])
        }
        switch page {
        case .home:
            return .home
        case .spotifyHome:
            return spotify([
                ScreenElement(id: "e1", role: .staticText, label: "Good evening"),
                ScreenElement(id: "e2", role: .button, label: "Search"),
                ScreenElement(id: "e3", role: .cell, label: "Liked Songs, Playlist"),
                ScreenElement(id: "e4", role: .cell, label: "Daily Mix 1, Playlist"),
            ])
        case .search(let query):
            let results = query.lowercased().contains("telugu") ? [
                ScreenElement(id: "e7", role: .cell, label: "Top Telugu Hits, Playlist"),
                ScreenElement(id: "e8", role: .cell, label: "Telugu Melodies, Playlist"),
                ScreenElement(id: "e9", role: .cell, label: "Sid Sriram, Artist"),
            ] : [ScreenElement(id: "e7", role: .cell, label: "Today's Top Hits, Playlist")]
            return spotify([
                ScreenElement(id: "e1", role: .searchField, label: "What do you want to listen to?", value: query),
                ScreenElement(id: "e2", role: .staticText, label: query.isEmpty ? "Browse all" : "Top results"),
            ] + results)
        case .playlist(let name):
            return spotify([
                ScreenElement(id: "e1", role: .button, label: "Back"),
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .button, label: "Play"),
                ScreenElement(id: "e4", role: .button, label: "Shuffle"),
                ScreenElement(id: "e5", role: .button, label: "Buy Premium"),
                ScreenElement(id: "e6", role: .cell, label: "Samajavaragamana, Sid Sriram"),
            ])
        case .playing(let name):
            return spotify([
                ScreenElement(id: "e2", role: .staticText, label: name),
                ScreenElement(id: "e3", role: .button, label: "Pause"),
                ScreenElement(id: "e4", role: .staticText, label: "Now playing: Samajavaragamana"),
            ])
        }
    }
}

struct AskOnTerminal: ConfirmationGate {
    func confirm(_ summary: String) async -> Bool {
        print("  ? confirm: \(summary) [y/N] ", terminator: "")
        return readLine()?.lowercased().hasPrefix("y") == true
    }
}

let env = ProcessInfo.processInfo.environment
let command = CommandLine.arguments.dropFirst().joined(separator: " ").isEmpty
    ? "play telugu songs on spotify" : CommandLine.arguments.dropFirst().joined(separator: " ")

let model: SystemOneClient
if let kev = env["KEV_URL"].flatMap(URL.init(string:)) {
    model = .kev(baseURL: kev, apiKey: env["KEV_API_KEY"] ?? "local")
} else if let key = env["TYPESAFE_API_KEY"], !key.isEmpty {
    model = .jev(apiKey: key)
} else {
    FileHandle.standardError.write(Data("Set KEV_URL or TYPESAFE_API_KEY.\n".utf8))
    exit(2)
}

print("model: \(model.name) — \"\(command)\"")
let recipes = MemoryRecipeStore()
let telemetry = TelemetryQueue(url: FileManager.default.temporaryDirectory.appending(path: "computah-sim-telemetry.jsonl"))
var playing = false
// Run twice on a fresh phone: the first run uses the Kev loop and saves a recipe; the second replays it.
for round in 1...2 {
    let phone = SimulatedPhone()
    let started = Date()
    let loop = AgentLoop(model: model, screen: phone, gate: AskOnTerminal())
    let outcome = await TaskPipeline(loop: loop, store: recipes, telemetry: telemetry, installID: "sim").run(command) { event in
        switch event {
        case .classified(let s): print("  classify \(s)")
        case .replaying(let s): print("  cache    \(s)")
        case .fellBack(let s): print("  fallback \(s)")
        case .retrying(let n): print("  retry    try \(n)")
        case .observing(let s): print("  observe  \(s)")
        case .decided(let s): print("  decide   \(s)")
        case .awaitingConfirmation(let s): print("  confirm  \(s)")
        case .acted(let s): print("  act      \(s)")
        case .verified(let s): print("  verify   \(s)")
        case .finished: break
        }
    }
    let path = telemetry.pending().last?.path ?? "?"
    print("run \(round) [\(path)]: \(outcome.spoken)  (\(String(format: "%.1f", Date().timeIntervalSince(started)))s, playing=\(phone.isPlaying))")
    playing = phone.isPlaying
    if !playing { break }
}
exit(playing ? 0 : 1)
