import Foundation
import Testing
@testable import ComputahMobileCore

@Suite struct SourceTokenTests {
    @Test func tokenizesWithUTF16Positions() {
        let tokens = SourceTokens("Open apple.com, then type “héllo 👋”")
        #expect(tokens.tokens.map(\.text) == ["Open", "apple.com", ",", "then", "type", "“", "héllo", "👋", "”"])
        #expect(tokens.span(from: "t1", to: "t1") == "apple.com")
    }

    @Test func spanKeepsOriginalTextAndStripsQuotes() {
        let tokens = SourceTokens("type \"Hello,  World\" now")
        let start = tokens.tokens.first { $0.text == "\"" }!.id
        let end = tokens.tokens.last { $0.text == "\"" }!.id
        #expect(tokens.span(from: start, to: end) == "Hello,  World")
    }

    @Test func reversedSpanIsRejected() {
        #expect(SourceTokens("a b c").span(from: "t2", to: "t0") == nil)
    }
}

@Suite struct CatalogTests {
    @Test func linkTemplatesEncodeValues() {
        let spotify = Catalog.standard.links.first { $0.id == "spotify_search" }!
        #expect(spotify.url(value: "telugu songs")?.absoluteString == "spotify:search:telugu%20songs")
        #expect(spotify.url(value: nil) == nil)
        let shortcut = Catalog.standard.links.first { $0.id == "run_shortcut" }!
        #expect(shortcut.url(value: "Morning & Gym")?.absoluteString == "shortcuts://run-shortcut?name=Morning%20%26%20Gym")
    }
}

@Suite struct SafetyTests {
    @Test func secureAndHiddenElementsAreNeverOffered() {
        let loop = AgentLoop(model: FailingModel(), screen: FakeScreen([spotifyResults]))
        let ids = loop.actionOptions(spotifyResults).map(\.id)
        #expect(!ids.contains { $0.hasPrefix("e11_") || $0.hasPrefix("e12_") })
        #expect(ids.contains("e1_type") && ids.contains("e7_tap") && ids.contains("swipe_up"))
    }

    @Test func riskyTapsNeedConfirmation() {
        #expect(SafetyPolicy.needsConfirmation(.tap(elementID: "e5"), on: playlist))
        #expect(!SafetyPolicy.needsConfirmation(.tap(elementID: "e3"), on: playlist))
        #expect(SafetyPolicy.needsConfirmation(.openURL(URL(string: "shortcuts://run-shortcut?name=x")!), on: .home))
        #expect(!SafetyPolicy.needsConfirmation(.openURL(URL(string: "spotify:search:x")!), on: .home))
        let screen = ScreenSnapshot(bundleID: "x", appName: "X", elements: [ScreenElement(id: "e9", role: .button, label: "Bookmarks")])
        #expect(!SafetyPolicy.needsConfirmation(.tap(elementID: "e9"), on: screen), "word match, not substring")
    }
}

@Suite struct AgentLoopTests {
    @Test func playsTeluguSongsOnSpotify() async {
        let command = "play telugu songs on spotify"
        let model = ScriptedModel([
            ["route": "open_link", "link": "spotify_search", "value_start": "t1", "value_end": "t2"],
            ["outcome": "progress"],
            ["route": "screen_action", "action": "e7_tap"],
            ["outcome": "progress"],
            ["route": "screen_action", "action": "e3_tap"],
            ["outcome": "complete"],
        ])
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, playlist, playlist, playlist])
        let outcome = await AgentLoop(model: model, screen: screen).run(command)
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions == [.openURL(URL(string: "spotify:search:telugu%20songs")!), .tap(elementID: "e7"), .tap(elementID: "e3")])
        #expect(model.calls[4].state["verified_progress"]?.contains("tap “Top Telugu Hits, Playlist”") == true)
    }

    @Test func opensAppFromCatalog() async {
        let model = ScriptedModel([["route": "open_app", "app": "com.apple.Preferences"], ["outcome": "complete"]])
        let screen = FakeScreen([.home])
        #expect(await AgentLoop(model: model, screen: screen).run("open settings") == .completed("open Settings"))
        #expect(screen.actions == [.openApp(bundleID: "com.apple.Preferences")])
    }

    @Test func typesExtractedTextIntoField() async {
        let model = ScriptedModel([["route": "screen_action", "action": "e1_type", "value_start": "t1", "value_end": "t2"], ["outcome": "complete"]])
        let screen = FakeScreen([spotifyResults])
        _ = await AgentLoop(model: model, screen: screen).run("search ilaiyaraaja hits")
        #expect(screen.actions == [.type(elementID: "e1", text: "ilaiyaraaja hits")])
    }

    @Test func abstentionStopsWithoutActing() async {
        let screen = FakeScreen([spotifyResults])
        let outcome = await AgentLoop(model: ScriptedModel([["route": nil]]), screen: screen).run("do something")
        #expect(outcome == .uncertain("I wasn't sure what to do next."))
        #expect(screen.actions.isEmpty)
    }

    @Test func declinedConfirmationSendsNothing() async {
        let screen = FakeScreen([playlist])
        let model = ScriptedModel([["route": "screen_action", "action": "e5_tap"]])
        let outcome = await AgentLoop(model: model, screen: screen, gate: Gate(answer: false)).run("get premium")
        #expect(outcome == .declined("tap “Buy Premium”"))
        #expect(screen.actions.isEmpty)
    }

    @Test func approvedConfirmationActs() async {
        let screen = FakeScreen([playlist])
        let model = ScriptedModel([["route": "screen_action", "action": "e5_tap"], ["outcome": "complete"]])
        #expect(await AgentLoop(model: model, screen: screen, gate: Gate(answer: true)).run("get premium") == .completed("tap “Buy Premium”"))
        #expect(screen.actions == [.tap(elementID: "e5")])
    }

    @Test func hallucinatedElementIsRejected() async {
        let screen = FakeScreen([playlist])
        let model = ScriptedModel([["route": "screen_action", "action": "e11_tap"]])
        #expect(await AgentLoop(model: model, screen: screen).run("x") == .uncertain("That control is gone."))
        #expect(screen.actions.isEmpty)
    }

    @Test func repeatedNoEffectStops() async {
        let model = ScriptedModel([
            ["route": "screen_action", "action": "swipe_up"], ["outcome": "no_effect"],
            ["route": "screen_action", "action": "swipe_up"], ["outcome": "no_effect"],
        ])
        let screen = FakeScreen([playlist])
        #expect(await AgentLoop(model: model, screen: screen).run("find more") == .uncertain("Nothing changed after I tried to scroll down."))
        #expect(screen.actions.count == 2)
    }

    @Test func linkWithoutValueAbstains() async {
        let model = ScriptedModel([["route": "open_link", "link": "spotify_search"]])
        #expect(await AgentLoop(model: model, screen: FakeScreen([.home])).run("spotify") == .uncertain("spotify_search needs words from the request."))
    }

    @Test func stepBudgetStops() async {
        let script = Array(repeating: [["route": "screen_action", "action": "swipe_up"], ["outcome": "progress"]], count: 3).flatMap { $0 }
        let loop = AgentLoop(model: ScriptedModel(script), screen: FakeScreen([playlist]), maxSteps: 3)
        #expect(await loop.run("keep going") == .uncertain("I ran out of steps after 3 tries."))
    }

    @Test func cancellationStopsBeforeActing() async {
        let screen = FakeScreen([playlist])
        let loop = AgentLoop(model: ScriptedModel([["route": "screen_action", "action": "swipe_up"]]), screen: screen)
        let task = Task { await loop.run("scroll") }
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(screen.actions.isEmpty)
    }
}

@Suite struct SystemOneClientTests {
    let question = ChoiceQuestion(key: "action", instructions: "Pick.", options: [ChoiceOption("a", "A"), ChoiceOption("b", "B")])

    @Test func encodesWireFormatAndDecodes() async throws {
        let transport = FakeTransport([(200, #"{"answers":{"action":{"type":"choice","choice":"b","confidence":0.8}}}"#)])
        let answers = try await SystemOneClient.jev(apiKey: "k", transport: transport).choose(state: ["original_request": "x"], questions: [question])
        #expect(answers["action"] == ChoiceAnswer(choice: "b", confidence: 0.8))
        let body = transport.bodies[0]
        #expect(body["model"] as? String == "jev-1.13.0")
        let criteria = ((body["questions"] as! [String: Any])["action"] as! [String: Any])["criteria"] as! [String: String]
        #expect(Set(criteria.keys) == ["a", "b", "none_here"])
        #expect(transport.headers[0]["Authorization"] == "Bearer k")
    }

    @Test func kevPresetTargetsLocalServer() async throws {
        let transport = FakeTransport([(200, #"{"answers":{"action":{"choice":"a","confidence":0.6,"probabilities":{"a":0.6,"b":0.3,"none_here":0.1}}}}"#)])
        let kev = SystemOneClient.kev(baseURL: URL(string: "http://192.168.1.20:8009")!, transport: transport)
        _ = try await kev.choose(state: [:], questions: [question])
        #expect(transport.urls[0].absoluteString == "http://192.168.1.20:8009/v1/systemone")
        #expect(transport.bodies[0]["model"] as? String == "kev-latest")
        #expect(kev.optionBudget == 32)
    }

    @Test func noneHereMapsToNil() async throws {
        let transport = FakeTransport([(200, #"{"answers":{"action":{"choice":"none_here","confidence":0.7}}}"#)])
        let answers = try await SystemOneClient(apiKey: "k", transport: transport).choose(state: [:], questions: [question])
        #expect(answers["action"]?.choice == nil)
    }

    @Test func unofferedIDIsRejected() async {
        let transport = FakeTransport([(200, #"{"answers":{"action":{"choice":"zzz","confidence":0.9}}}"#)])
        await #expect(throws: ChoiceModelError.self) {
            try await SystemOneClient(apiKey: "k", transport: transport).choose(state: [:], questions: [question])
        }
    }

    @Test func contextLimitIsRecognized() async {
        let transport = FakeTransport([(400, #"{"error":"max_tokens_exceeded"}"#)])
        await #expect(throws: ChoiceModelError.contextLimit) {
            try await SystemOneClient(apiKey: "k", transport: transport).choose(state: [:], questions: [question])
        }
    }

    @Test func largeOptionListsSplitThenCompareFinalists() async throws {
        let big = ChoiceQuestion(key: "action", instructions: "Pick.", options: (0..<5).map { ChoiceOption("o\($0)", "O\($0)") })
        let transport = FakeTransport([
            (200, #"{"answers":{"action_part0":{"choice":"o1","confidence":0.6},"action_part1":{"choice":"o3","confidence":0.7},"action_part2":{"choice":"none_here","confidence":0.9}}}"#),
            (200, #"{"answers":{"action":{"choice":"o3","confidence":0.9}}}"#),
        ])
        let answers = try await SystemOneClient(apiKey: "k", optionBudget: 2, transport: transport).choose(state: [:], questions: [big])
        #expect(answers["action"]?.choice == "o3")
        let finalCriteria = ((transport.bodies[1]["questions"] as! [String: Any])["action"] as! [String: Any])["criteria"] as! [String: String]
        #expect(Set(finalCriteria.keys) == ["o1", "o3", "none_here"])
    }

    @Test func unanimousAbstentionIsPreserved() async throws {
        let big = ChoiceQuestion(key: "action", instructions: "Pick.", options: (0..<4).map { ChoiceOption("o\($0)", "O\($0)") })
        let transport = FakeTransport([
            (200, #"{"answers":{"action_part0":{"choice":"none_here","confidence":0.9},"action_part1":{"choice":"none_here","confidence":0.8}}}"#),
        ])
        let answers = try await SystemOneClient(apiKey: "k", optionBudget: 2, transport: transport).choose(state: [:], questions: [big])
        #expect(answers["action"]?.choice == nil)
        #expect(transport.bodies.count == 1)
    }

    @Test func fallbackUsedOnlyOnFailure() async throws {
        let local = ScriptedModel([["action": "a"]])
        let answers = try await FallbackChoiceModel(primary: FailingModel(), fallback: local).choose(state: [:], questions: [question])
        #expect(answers["action"]?.choice == "a")
    }
}

@Suite struct HandsTests {
    static let token = "0123456789abcdef0123"

    func service(_ script: [[String: String?]], screens: [ScreenSnapshot], spoken: SpokenLog = SpokenLog(),
                 timeout: Duration = .seconds(5)) -> AgentService {
        AgentService(settings: ModelSettings(), confirmationTimeout: timeout, speak: { spoken.add($0) }) { _, gate in
            AgentLoop(model: ScriptedModel(script), screen: FakeScreen(screens), gate: gate)
        }
    }

    @Test func rejectsMissingToken() async {
        let router = HandsRouter(service: service([], screens: [.home]), token: Self.token)
        #expect(await router.handle(method: "GET", path: "/status", headers: [:], body: Data()).status == 401)
        #expect(await router.handle(method: "GET", path: "/status", headers: ["X-Computah-Token": Self.token], body: Data()).status == 200)
    }

    @Test func runReportsOutcomeAndSpeaks() async throws {
        let spoken = SpokenLog()
        let svc = service([["route": "open_app", "app": "com.spotify.client"], ["outcome": "complete"]], screens: [.home], spoken: spoken)
        let router = HandsRouter(service: svc, token: Self.token)
        let response = await router.handle(method: "POST", path: "/run", headers: [HandsRouter.tokenHeader: Self.token],
                                           body: Data(#"{"command":"open spotify"}"#.utf8))
        #expect(response.status == 202)
        await svc.wait()
        let status = await svc.current()
        #expect(status.outcome == .completed("open Spotify"))
        #expect(status.events.first == .observing("Home Screen"))
        #expect(spoken.items == ["Done. open Spotify."])
    }

    @Test func confirmationViaRouterApproves() async throws {
        let spoken = SpokenLog()
        let svc = service([["route": "screen_action", "action": "e5_tap"], ["outcome": "complete"]], screens: [playlist], spoken: spoken)
        let router = HandsRouter(service: svc, token: Self.token)
        let auth = [HandsRouter.tokenHeader: Self.token]
        _ = await router.handle(method: "POST", path: "/run", headers: auth, body: Data(#"{"command":"get premium"}"#.utf8))
        for _ in 0..<200 where await svc.current().pendingConfirmation == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await svc.current().pendingConfirmation == "tap “Buy Premium”")
        #expect(await router.handle(method: "POST", path: "/confirm", headers: auth, body: Data(#"{"approve":true}"#.utf8)).status == 200)
        await svc.wait()
        #expect(await svc.current().outcome == .completed("tap “Buy Premium”"))
        #expect(spoken.items.first == "Should I tap “Buy Premium”? Say, Hey Siri, Computah yes.")
    }

    @Test func unansweredConfirmationExpires() async {
        let svc = service([["route": "screen_action", "action": "e5_tap"]], screens: [playlist], timeout: .milliseconds(50))
        try? await svc.run("get premium")
        await svc.wait()
        #expect(await svc.current().outcome == .declined("tap “Buy Premium”"))
    }

    @Test func newCommandCancelsOld() async throws {
        let svc = service([["route": "screen_action", "action": "e5_tap"]], screens: [playlist])
        try await svc.run("get premium")
        for _ in 0..<200 where await svc.current().pendingConfirmation == nil { try await Task.sleep(for: .milliseconds(10)) }
        await svc.cancel()
        await svc.wait()
        #expect(await svc.current().outcome == .cancelled)
        #expect(await svc.answer(true) == false)
    }

    @Test func clientSendsTokenAndDecodes() async throws {
        let transport = FakeTransport([(202, #"{"command":"x","running":true,"events":[],"settings":"kev"}"#)])
        let status = try await HandsClient(token: Self.token, transport: transport).run("x")
        #expect(status.running && status.settings == .kev)
        #expect(transport.urls[0].absoluteString == "http://127.0.0.1:8100/run")
        #expect(transport.headers[0][HandsRouter.tokenHeader] == Self.token)
    }
}

final class SpokenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var items: [String] { lock.withLock { stored } }
    func add(_ s: String) { lock.withLock { stored.append(s) } }
}

@Suite struct HTTPMessageTests {
    @Test func parsesRequestWithBody() {
        let raw = "POST /run?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Computah-Token: abc\r\nContent-Length: 13\r\n\r\n{\"command\":1}"
        guard case .complete(let message) = HTTPMessage.parse(Data(raw.utf8)) else { Issue.record("not parsed"); return }
        #expect(message.method == "POST" && message.path == "/run")
        #expect(message.headers["x-computah-token"] == "abc")
        #expect(message.body == Data("{\"command\":1}".utf8))
    }

    @Test func waitsForFullBody() {
        #expect(HTTPMessage.parse(Data("POST /run HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}".utf8)) == .incomplete)
        #expect(HTTPMessage.parse(Data("GET /status HTTP/1.1\r\n".utf8)) == .incomplete)
    }

    @Test func rejectsGarbage() {
        #expect(HTTPMessage.parse(Data("hello\r\n\r\n".utf8)) == .invalid)
        #expect(HTTPMessage.parse(Data("GET / HTTP/1.1\r\nContent-Length: -4\r\n\r\n".utf8)) == .invalid)
    }
}
