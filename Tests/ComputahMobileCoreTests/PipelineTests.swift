import Foundation
import Testing
@testable import ComputahMobileCore

/// Always gives one answer with a set confidence.
struct FixedModel: ChoiceModel {
    let name = "fixed"
    let choice: String?
    let confidence: Double
    func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        Dictionary(uniqueKeysWithValues: questions.map { ($0.key, ChoiceAnswer(choice: choice, confidence: confidence)) })
    }
}

final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AgentEvent] = []
    var events: [AgentEvent] { lock.withLock { stored } }
    func add(_ e: AgentEvent) { lock.withLock { stored.append(e) } }
}

final class MemoryTelemetry: TelemetrySink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TelemetryRecord] = []
    var records: [TelemetryRecord] { lock.withLock { stored } }
    func record(_ record: TelemetryRecord) { lock.withLock { stored.append(record) } }
}

let topHits = ElementMatch(role: .cell, label: "Top Telugu Hits, Playlist")
let playButton = ElementMatch(role: .button, label: "Play")
let spotifyRecipe = Recipe.make(command: "play telugu songs on spotify", steps: [
    .openLink(id: "spotify_search", value: .literal("telugu songs")), .tap(topHits), .tap(playButton),
], taskClass: .safe)

func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "computah-tests-\(UUID().uuidString)").appending(path: name)
}

@Suite struct RecipeTests {
    @Test func templateReplacesRequestValuesWithSlots() {
        #expect(spotifyRecipe.template == "play {s0} on spotify")
        #expect(spotifyRecipe.steps[0] == .openLink(id: "spotify_search", value: .slot("s0")))
        #expect(spotifyRecipe.steps[1] == .tap(topHits))
    }

    @Test func matchFillsSlotsWithOriginalText() {
        #expect(spotifyRecipe.match("Play Sid Sriram on Spotify") == ["s0": "Sid Sriram"])
        #expect(spotifyRecipe.match("play on spotify") == nil, "a slot needs at least one word")
        #expect(spotifyRecipe.match("open settings") == nil)
    }

    @Test func quotedValuesLoseTheirQuotes() {
        let recipe = Recipe.make(command: "search \"lofi beats\" now", steps: [
            .type(ElementMatch(role: .searchField, label: "Search"), .literal("lofi beats")),
        ], taskClass: .safe)
        #expect(recipe.template == "search {s0} now")
        #expect(recipe.match("search “rain sounds” now") == ["s0": "rain sounds"])
    }

    @Test func storeReplacesSameTemplateAndKeepsUses() {
        let store = MemoryRecipeStore()
        store.save(spotifyRecipe)
        store.save(spotifyRecipe)
        #expect(store.recipes.count == 1 && store.recipes[0].uses == 2)
        #expect(store.lookup("play anirudh on spotify")?.slots == ["s0": "anirudh"])
    }

    @Test func fileStoreSurvivesReload() {
        let url = tempURL("recipes.json")
        FileRecipeStore(url: url).save(spotifyRecipe)
        #expect(FileRecipeStore(url: url).lookup("play lofi on spotify")?.recipe.template == "play {s0} on spotify")
    }
}

@Suite struct ClassifierTests {
    @Test func rulesSortRequests() {
        #expect(TaskClassifier.rules("book a train from bangalore to mumbai") == .needsReview)
        #expect(TaskClassifier.rules("plan my travel, find a flight to mumbai") == .needsReview)
        #expect(TaskClassifier.rules("open claude and start a conversation about STT services") == .oneOff)
        #expect(TaskClassifier.rules("do some research related to STT services") == .oneOff)
        #expect(TaskClassifier.rules("play telugu songs on spotify") == .safe)
        #expect(TaskClassifier.rules("open my notes and add this") == .safe)
    }

    @Test func kevCanRaiseButNeverLower() async {
        #expect(await TaskClassifier(model: FixedModel(choice: "needs_review", confidence: 0.9)).classify("open my notes") == .needsReview)
        #expect(await TaskClassifier(model: FixedModel(choice: "safe", confidence: 0.99)).classify("send money to ravi") == .needsReview)
        #expect(await TaskClassifier(model: FixedModel(choice: "one_off", confidence: 0.9)).classify("open my notes") == .oneOff)
    }

    @Test func lowConfidenceGoesToReview() async {
        #expect(await TaskClassifier(model: FixedModel(choice: "safe", confidence: 0.4)).classify("open my notes") == .needsReview)
    }

    @Test func modelFailureKeepsRules() async {
        #expect(await TaskClassifier(model: FailingModel()).classify("play lofi on spotify") == .safe)
    }
}

@Suite struct ImpliedRouteTests {
    @Test func abstainedRouteFollowsTheNamedApp() async {
        let model = ScriptedModel([["route": nil, "app": "com.spotify.client"], ["outcome": "complete"]])
        let screen = FakeScreen([.home])
        #expect(await AgentLoop(model: model, screen: screen).run("open spotify") == .completed("open Spotify"))
        #expect(screen.actions == [.openApp(bundleID: "com.spotify.client")])
    }

    @Test func abstainedRouteFollowsAChosenScreenAction() async {
        let model = ScriptedModel([["route": nil, "app": "com.spotify.client", "action": "e3_tap"], ["outcome": "complete"]])
        let screen = FakeScreen([playlist])
        #expect(await AgentLoop(model: model, screen: screen).run("play it") == .completed("tap “Play”"))
    }

    @Test func openedAppCountsAsProgressEvenIfVerifyDisagrees() async {
        let spotifyHome = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [])
        let model = ScriptedModel([["route": "open_app", "app": "com.spotify.client"], ["outcome": "no_effect"], ["route": nil]])
        let screen = FakeScreen([.home, spotifyHome])
        _ = await AgentLoop(model: model, screen: screen).run("open spotify")
        #expect(model.calls.last?.state["verified_progress"] == "open Spotify")
    }

    @Test func abstainedRouteWithNothingConcreteStillStops() async {
        let screen = FakeScreen([.home])
        let model = ScriptedModel([["route": nil, "app": "com.apple.springboard"]])
        #expect(await AgentLoop(model: model, screen: screen).run("x") == .uncertain("I wasn't sure what to do next."))
        #expect(screen.actions.isEmpty)
    }

    @Test func riskyImpliedActionStillAsks() async {
        let model = ScriptedModel([["route": nil, "action": "e5_tap"]])
        let screen = FakeScreen([playlist])
        #expect(await AgentLoop(model: model, screen: screen, gate: Gate(answer: false)).run("get premium") == .declined("tap “Buy Premium”"))
        #expect(screen.actions.isEmpty)
    }
}

@Suite struct ReplayerTests {
    @Test func riskyStepStillAsks() async {
        let recipe = Recipe(template: "get premium", steps: [.tap(ElementMatch(role: .button, label: "Buy Premium"))], taskClass: .needsReview)
        let screen = FakeScreen([playlist])
        let result = await RecipeReplayer(screen: screen, gate: Gate(answer: false)).replay(RecipeMatch(recipe: recipe, slots: [:]))
        #expect(result == .declined("tap “Buy Premium”"))
        #expect(screen.actions.isEmpty)
    }
}

@Suite struct PipelineTests {
    func pipeline(_ model: any ChoiceModel, _ screen: FakeScreen, gate: Bool = true, store: MemoryRecipeStore = MemoryRecipeStore(),
                  telemetry: MemoryTelemetry = MemoryTelemetry()) -> TaskPipeline {
        TaskPipeline(loop: AgentLoop(model: model, screen: screen, gate: Gate(answer: gate)), classifier: TaskClassifier(),
                     store: store, telemetry: telemetry, installID: "test")
    }

    @Test func missRunsKevAndSavesRecipe() async {
        let model = ScriptedModel([
            ["route": "open_link", "link": "spotify_search", "value_start": "t1", "value_end": "t2"], ["outcome": "progress"],
            ["route": "screen_action", "action": "e7_tap"], ["outcome": "progress"],
            ["route": "screen_action", "action": "e3_tap"], ["outcome": "complete"],
        ])
        let store = MemoryRecipeStore(), telemetry = MemoryTelemetry()
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, playlist, playlist, playlist])
        let outcome = await pipeline(model, screen, store: store, telemetry: telemetry).run("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(store.recipes.map(\.template) == ["play {s0} on spotify"])
        #expect(store.recipes[0].steps == spotifyRecipe.steps)
        #expect(telemetry.records.map(\.path) == ["kev"])
    }

    @Test func hitReplaysWithOnlyTheEvalCall() async {
        let model = ScriptedModel([["done": "done"]])
        let store = MemoryRecipeStore([spotifyRecipe]), telemetry = MemoryTelemetry()
        let screen = FakeScreen([.home, spotifyResults, playlist, playlist])
        let outcome = await pipeline(model, screen, store: store, telemetry: telemetry).run("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions == [.openURL(URL(string: "spotify:search:telugu%20songs")!), .tap(elementID: "e7"), .tap(elementID: "e3")])
        #expect(model.calls.count == 1)
        #expect(telemetry.records.map(\.path) == ["cache"])
        #expect(store.recipes[0].uses == 1)
    }

    @Test func divergenceHandsOverToKevWithProgress() async {
        let changed = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify",
                                     elements: spotifyResults.elements.filter { $0.id != "e7" })
        let model = ScriptedModel([["route": "screen_action", "action": "e9_tap"], ["outcome": "complete"]])
        let telemetry = MemoryTelemetry(), events = EventBox()
        let screen = FakeScreen([.home, changed, changed, playlist])
        let outcome = await pipeline(model, screen, store: MemoryRecipeStore([spotifyRecipe]), telemetry: telemetry)
            .run("play telugu songs on spotify") { events.add($0) }
        #expect(outcome == .completed("tap “Telugu Melodies, Playlist”"))
        #expect(screen.actions == [.openURL(URL(string: "spotify:search:telugu%20songs")!), .tap(elementID: "e9")])
        #expect(model.calls[0].state["verified_progress"] == "open spotify_search for “telugu songs”")
        #expect(events.events.contains { if case .fellBack = $0 { true } else { false } })
        #expect(telemetry.records.map(\.path) == ["cache+kev"])
    }

    @Test func oneOffIsNeverCached() async {
        let model = ScriptedModel([["route": "open_app", "app": "com.apple.Preferences"], ["outcome": "complete"]])
        let store = MemoryRecipeStore()
        let outcome = await pipeline(model, FakeScreen([.home]), store: store).run("explain how wifi works")
        #expect(outcome == .completed("open Settings"))
        #expect(store.recipes.isEmpty)
    }

    @Test func declinedPlanTouchesNothing() async {
        let model = ScriptedModel([])
        let screen = FakeScreen([.home])
        let outcome = await pipeline(model, screen, gate: false).run("book a train from bangalore to mumbai")
        #expect(outcome == .declined("start that task"))
        #expect(screen.actions.isEmpty && model.calls.isEmpty)
    }

    @Test func threeFailedTriesGiveCapabilityMessage() async {
        let model = ScriptedModel([["route": nil], ["route": nil], ["route": nil]])
        let telemetry = MemoryTelemetry(), events = EventBox()
        let outcome = await pipeline(model, FakeScreen([.home]), telemetry: telemetry).run("open the thing") { events.add($0) }
        #expect(outcome == .uncertain(TaskPipeline.capabilityMessage))
        #expect(events.events.filter { if case .retrying = $0 { true } else { false } } == [.retrying(2), .retrying(3)])
        #expect(telemetry.records.first?.attempts == 3 && telemetry.records.first?.isFailure == true)
    }
}

@Suite struct TelemetryTests {
    @Test func recordsHoldNoUserData() throws {
        let record = TelemetryRecord(installID: "abc", taskClass: .safe, path: "kev", attempts: 1, outcome: .completed("tap “Play”"),
                                     seconds: 1.23, model: "kev", confirmations: 0, steps: spotifyRecipe.steps.map {
                                         $0 == spotifyRecipe.steps[0] ? .openLink(id: "spotify_search", value: .literal("telugu songs")) : $0
                                     })
        let json = String(decoding: try TelemetryQueue.encoder.encode(record), as: UTF8.self)
        #expect(!json.lowercased().contains("telugu"))
        #expect(!json.contains("Play\""))
        #expect(json.contains("\"action\":\"tap\"") && json.contains("\"role\":\"cell\""))
    }

    @Test func uploaderSendsAndClears() async throws {
        let queue = TelemetryQueue(url: tempURL("t.jsonl"))
        for _ in 0..<2 {
            queue.record(TelemetryRecord(installID: "i", taskClass: .safe, path: "kev", attempts: 1, outcome: .cancelled,
                                         seconds: 0, model: "m", confirmations: 0, steps: []))
        }
        let failing = TelemetryUploader(queue: queue, endpoint: URL(string: "https://example.com/t")!, transport: FakeTransport([(500, "")]))
        await #expect(throws: ChoiceModelError.self) { try await failing.flush() }
        #expect(queue.pending().count == 2)
        let ok = TelemetryUploader(queue: queue, endpoint: URL(string: "https://example.com/t")!, transport: FakeTransport([(201, "")]))
        #expect(try await ok.flush() == 2)
        #expect(queue.pending().isEmpty)
    }

    func queued(_ n: Int) -> TelemetryQueue {
        let queue = TelemetryQueue(url: tempURL("t.jsonl"))
        for _ in 0..<n {
            queue.record(TelemetryRecord(installID: "i", taskClass: .safe, path: "kev", attempts: 1, outcome: .completed("x"),
                                         seconds: 0, model: "m", confirmations: 0, steps: []))
        }
        return queue
    }

    @Test func recordUsesTableColumnNames() throws {
        let record = TelemetryRecord(installID: "", taskClass: .needsReview, path: "cache", attempts: 1, outcome: .failed("x"),
                                     seconds: 0, model: "", confirmations: 0, steps: [])
        let keys = try #require(try JSONSerialization.jsonObject(with: TelemetryQueue.encoder.encode(record)) as? [String: Any]).keys
        #expect(Set(keys) == ["id", "install_id", "ran_at", "task_class", "path", "attempts", "outcome", "seconds", "model",
                              "confirmations", "steps"])
        #expect(record.installID == "unknown" && record.model == "unknown", "empty values would break the table's checks")
    }

    @Test func supabasePresetTargetsTableWithPublishableKey() async throws {
        let transport = FakeTransport([(201, "")])
        let up = TelemetryUploader.supabase(projectURL: URL(string: "https://abc.supabase.co")!, publishableKey: "sb_publishable_x",
                                            queue: queued(1), transport: transport)
        #expect(try await up.flush() == 1)
        #expect(transport.urls.first?.absoluteString == "https://abc.supabase.co/rest/v1/telemetry_runs")
        #expect(transport.headers.first?["apikey"] == "sb_publishable_x")
        #expect(transport.headers.first?["Prefer"] == "return=minimal")
        #expect(transport.headers.first?["Authorization"] == nil)
    }

    @Test func duplicateOrBadRowNeverBlocksTheQueue() async throws {
        let queue = queued(3)
        // Batch fails with a duplicate; then one stored, one already stored, one rejected for good.
        let up = TelemetryUploader(queue: queue, endpoint: URL(string: "https://example.com/t")!,
                                   transport: FakeTransport([(409, ""), (201, ""), (409, ""), (400, "")]))
        #expect(try await up.flush() == 3)
        #expect(queue.pending().isEmpty)
    }

    @Test func serverErrorDuringRetryKeepsTheRest() async throws {
        let queue = queued(3)
        let up = TelemetryUploader(queue: queue, endpoint: URL(string: "https://example.com/t")!,
                                   transport: FakeTransport([(409, ""), (201, ""), (503, "")]))
        await #expect(throws: ChoiceModelError.self) { try await up.flush() }
        #expect(queue.pending().count == 2)
    }

    @Test func plainHTTPEndpointIsRefused() async {
        let queue = TelemetryQueue(url: tempURL("t.jsonl"))
        queue.record(TelemetryRecord(installID: "i", taskClass: .safe, path: "kev", attempts: 1, outcome: .cancelled,
                                     seconds: 0, model: "m", confirmations: 0, steps: []))
        let up = TelemetryUploader(queue: queue, endpoint: URL(string: "http://example.com/t")!, transport: FakeTransport([]))
        await #expect(throws: ChoiceModelError.self) { try await up.flush() }
    }
}
