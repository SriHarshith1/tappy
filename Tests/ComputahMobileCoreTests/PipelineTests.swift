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
        #expect(await TaskClassifier(model: FixedModel(choice: "safe", confidence: 0.05)).classify("open my notes") == .needsReview)
        #expect(await TaskClassifier(model: FixedModel(choice: "safe", confidence: 0.3)).classify("open my notes") == .safe)
    }

    @Test func modelFailureKeepsRules() async {
        #expect(await TaskClassifier(model: FailingModel()).classify("play lofi on spotify") == .safe)
    }
}

@Suite struct MenuTests {
    @Test func parserFindsAppAndSearchWords() {
        let p = { (text: String) in ParsedRequest(text, catalog: .standard) }
        #expect(p("play telugu songs on spotify").app?.name == "Spotify")
        #expect(p("play telugu songs on spotify").query == "telugu songs")
        #expect(p("search YouTube for lofi beats").query == "lofi beats")
        #expect(p("type hello into notes").app?.name == "Notes")
        #expect(p("type hello into notes").query == "hello")
        #expect(p("open settings").query == nil)
        #expect(p("play \"Naatu Naatu\" on apple music").app?.name == "Music")
        #expect(p("play \"Naatu Naatu\" on apple music").query == "Naatu Naatu")
    }

    @Test func homeScreenMenuPutsTheSearchLinkFirst() {
        let loop = AgentLoop(model: FailingModel(), screen: FakeScreen([.home]))
        let ids = loop.menu(for: "play telugu songs on spotify", screen: .home, progress: []).map(\.id)
        #expect(Array(ids.prefix(2)) == ["link_spotify_search", "open_com.spotify.client"])
        #expect(!ids.contains(ActionMenu.doneID), "done is offered only after progress")
    }

    @Test func screenMenuRanksMatchingElementsHigher() {
        let loop = AgentLoop(model: FailingModel(), screen: FakeScreen([spotifyResults]))
        let menu = loop.menu(for: "play top telugu hits", screen: spotifyResults, progress: ["open Spotify"])
        #expect(menu.first?.id == "e7_tap")
        #expect(menu.last?.id == ActionMenu.doneID)
        #expect(menu.count <= 13)
    }

    @Test func visibleChangeCountsAsProgressEvenIfVerifyDisagrees() async {
        let model = ScriptedModel([["next": "open_com.spotify.client"], ["outcome": "not_yet"], ["next": nil]])
        let screen = FakeScreen([.home, spotifyHome])
        _ = await AgentLoop(model: model, screen: screen, playbooks: []).run("go to spotify")
        #expect(model.calls.last?.state["verified_progress"] == "open Spotify")
    }

    @Test func aStepThatWorkedIsNotOfferedAgain() {
        let loop = AgentLoop(model: FailingModel(), screen: FakeScreen([spotifyResults]))
        let ids = loop.menu(for: "play telugu songs on spotify", screen: spotifyResults,
                            progress: ["open spotify_search for “telugu songs”"]).map(\.id)
        #expect(!ids.contains("link_spotify_search"))
        #expect(ids.contains("e7_tap"))
    }

    @Test func unchangedScreenIsNoEffectEvenIfVerifySaysProgress() async {
        let model = ScriptedModel([["next": "swipe_up"], ["outcome": "progress"], ["next": "swipe_down"], ["outcome": "progress"]])
        let screen = FakeScreen([playlist])
        #expect(await AgentLoop(model: model, screen: screen, maxMenuItems: 12).run("find more") == .uncertain("Nothing changed after I tried to go back."))
    }

    @Test func riskyMenuPickStillAsks() async {
        let model = ScriptedModel([["next": "e5_tap"]])
        let screen = FakeScreen([playlist])
        #expect(await AgentLoop(model: model, screen: screen, gate: Gate(answer: false)).run("get premium") == .declined("tap “Buy Premium”"))
        #expect(screen.actions.isEmpty)
    }

    @Test func wireKeepsMenuOrderWithNoneLast() throws {
        let client = SystemOneClient.kev(baseURL: URL(string: "http://127.0.0.1:8009")!)
        let q = ChoiceQuestion(key: "next", instructions: "Pick “one”.", options: [ChoiceOption("zeta", "Z \"quoted\""), ChoiceOption("alpha", "A")])
        let body = String(decoding: try client.encode(state: ["b": "2", "a": "1\n"], questions: [q]), as: UTF8.self)
        let z = try #require(body.range(of: "\"zeta\"")), a = try #require(body.range(of: "\"alpha\"")), n = try #require(body.range(of: "\"none_here\""))
        #expect(z.lowerBound < a.lowerBound && a.lowerBound < n.lowerBound)
        let ordered = String(decoding: try client.encode(state: ["observed_scene": "s", "verified_progress": "p", "original_request": "r"], questions: [q]), as: UTF8.self)
        let r = try #require(ordered.range(of: "original_request")), p = try #require(ordered.range(of: "verified_progress")),
            s = try #require(ordered.range(of: "observed_scene"))
        #expect(r.lowerBound < p.lowerBound && p.lowerBound < s.lowerBound, "the goal comes before the screen")
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        #expect((parsed["state"] as? [String: String])?["a"] == "1\n")
        #expect(((parsed["questions"] as? [String: Any])?["next"] as? [String: Any])?["instructions"] as? String == "Pick “one”.")
    }

    @Test func closeNoneYieldsToTheItemCodeAndModelAgreeOn() {
        let items = AgentLoop(model: FailingModel(), screen: FakeScreen([playlist]))
            .menu(for: "play telugu songs", screen: playlist, progress: ["tap “Telugu Melodies, Playlist”"])
        #expect(items.first?.id == "e3_tap")
        let close = ChoiceAnswer(choice: nil, confidence: 0.03, probabilities: ["none_here": 0.18, "e3_tap": 0.15, "done": 0.1])
        #expect(AgentLoop.agreedPick(close, items: items) == "e3_tap")
        let clear = ChoiceAnswer(choice: nil, confidence: 0.5, probabilities: ["none_here": 0.6, "e3_tap": 0.2])
        #expect(AgentLoop.agreedPick(clear, items: items) == nil, "a clear none stays none")
        let disagree = ChoiceAnswer(choice: nil, confidence: 0.03, probabilities: ["none_here": 0.18, "e4_tap": 0.16, "e3_tap": 0.1])
        #expect(AgentLoop.agreedPick(disagree, items: items) == nil, "the model's best is not the code's top item")
        let results = [ActionMenu.item("e7_tap", "A", .tap(elementID: "e7"), "tap A", .tap(ElementMatch(role: .cell, label: "A")), 1),
                       ActionMenu.item("e8_tap", "B", .tap(elementID: "e8"), "tap B", .tap(ElementMatch(role: .cell, label: "B")), 1)]
        let liveRun = ChoiceAnswer(choice: nil, confidence: 0.01, probabilities: ["none_here": 0.37, "e8_tap": 0.36, "e7_tap": 0.25])
        #expect(AgentLoop.agreedPick(liveRun, items: results, narrowed: true) == "e8_tap", "a playbook's list is all code-approved")
        #expect(AgentLoop.agreedPick(liveRun, items: results, narrowed: false) == nil)
        // Live YouTube run: none 0.47, top video 0.36 (also code's first) → two signals agree.
        let youtube = ChoiceAnswer(choice: nil, confidence: 0.1, probabilities: ["none_here": 0.47, "e7_tap": 0.36, "e8_tap": 0.17])
        #expect(AgentLoop.agreedPick(youtube, items: results, narrowed: true) == "e7_tap")
        let farOff = ChoiceAnswer(choice: nil, confidence: 0.4, probabilities: ["none_here": 0.7, "e7_tap": 0.2, "e8_tap": 0.1])
        #expect(AgentLoop.agreedPick(farOff, items: results, narrowed: true) == nil, "a clear none still stops")
    }

    @Test func probabilitiesGiveARelativeMargin() {
        #expect(abs(ChoiceAnswer(choice: "a", confidence: 0.1, probabilities: ["a": 0.4, "b": 0.17, "none_here": 0.1]).margin - 0.23) < 1e-9)
        #expect(ChoiceAnswer(choice: "a", confidence: 0.7).margin == 0.7)
    }
}

@Suite struct PlaybookTests {
    let play = ParsedRequest("play telugu songs on spotify", catalog: .standard)
    let searched = ["open spotify_search for “telugu songs”"]
    let playing = nowPlaying

    @Test func playSearchesFirstWithNoModel() {
        guard case .act(let item) = PlayMediaPlaybook().next(play, screen: .home, progress: [], catalog: .standard) else {
            Issue.record("expected a code step"); return
        }
        #expect(item.id == "link_spotify_search")
    }

    @Test func playNarrowsResultsToAFewForTheModel() {
        guard case .choose(let items) = PlayMediaPlaybook().next(play, screen: spotifyResults, progress: searched, catalog: .standard) else {
            Issue.record("expected a small choice"); return
        }
        #expect(items.count <= 4)
        #expect(items.map(\.id) == ["e7_tap", "e9_tap"], "cells only, best word match first")
    }

    @Test func playTapsPlayOnAPlaylistAndSeesWhenItPlays() {
        let tap = PlayMediaPlaybook().next(play, screen: playlist, progress: searched + ["tap “Top Telugu Hits, Playlist”"], catalog: .standard)
        guard case .act(let item) = tap else { Issue.record("expected a code step"); return }
        #expect(item.action == .tap(elementID: "e3"))
        #expect(PlayMediaPlaybook().next(play, screen: playing, progress: searched, catalog: .standard) == .done)
    }

    @Test func playbooksStayOutOfOtherTasks() {
        let notes = ParsedRequest("add milk to my notes", catalog: .standard)
        #expect(PlayMediaPlaybook().next(notes, screen: .home, progress: [], catalog: .standard) == nil)
        #expect(OpenAppPlaybook().next(notes, screen: .home, progress: [], catalog: .standard) == nil)
    }

    @Test func openAppIsDoneWhenTheAppIsInFront() {
        let open = ParsedRequest("open spotify", catalog: .standard)
        #expect(OpenAppPlaybook().next(open, screen: spotifyHome, progress: ["open Spotify"], catalog: .standard) == .done)
        guard case .act(let item) = OpenAppPlaybook().next(open, screen: .home, progress: [], catalog: .standard) else {
            Issue.record("expected a code step"); return
        }
        #expect(item.action == .openApp(bundleID: "com.spotify.client"))
    }

    @Test func playbookOverrulesAnEarlyCompleteAndEndsWhenMusicPlays() async {
        // The model says "complete" after the playlist opens; the playbook knows Play is still missing.
        let model = ScriptedModel([["next": "e7_tap"]])
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, playlist, playlist, playing])
        let outcome = await AgentLoop(model: model, screen: screen).run("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions.last == .tap(elementID: "e3"))
        #expect(model.calls.count == 1, "the playbook owns the task: the model only picks the result, never verifies")
    }

    @Test func verifyIsOneYesNoQuestion() async {
        let model = ScriptedModel([["next": "open_com.apple.Preferences"], ["outcome": "complete"]])
        _ = await AgentLoop(model: model, screen: FakeScreen([.home, settingsHome]), playbooks: []).run("go to settings")
        #expect(model.calls.count == 2)
        #expect(model.calls[1].questions.first?.options.map(\.id) == ["complete", "not_yet"])
    }
}

@Suite struct RecoveryTests {
    let request = ParsedRequest("play telugu songs on spotify", catalog: .standard)
    let popup = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
        ScreenElement(id: "p0", role: .staticText, label: "Try Premium free for 1 month"),
        ScreenElement(id: "p1", role: .button, label: "Try free"),
        ScreenElement(id: "p2", role: .button, label: "Not now"),
    ])
    let stuck = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
        ScreenElement(id: "e1", role: .button, label: "Cancel"), ScreenElement(id: "e2", role: .staticText, label: "Loading"),
    ])

    @Test func ladderClosesPopupThenScrollsThenGoesBackThenReopens() {
        let next = { (screen: ScreenSnapshot, progress: [String]) in
            Recovery.next(self.request, screen: screen, progress: progress, catalog: .standard)?.summary
        }
        #expect(next(popup, []) == "tap “Not now”")
        #expect(next(stuck, []) == "scroll down", "Cancel is never tapped: in search bars it clears the search")
        #expect(next(stuck, ["scroll down (no visible effect)"]) == "go back")
        #expect(next(stuck, ["scroll down", "go back"]) == "open Spotify")
        #expect(next(stuck, ["scroll down", "go back", "scroll down", "go back"]) == nil, "the ladder has a step limit")
    }

    @Test func popupIsClosedByCodeAndNeverSavedInTheRecipe() async {
        let model = ScriptedModel([["next": "e7_tap"]])
        let screen = FakeScreen([.home, popup, popup, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let loop = AgentLoop(model: model, screen: screen)
        let (outcome, trace, _) = await loop.runTraced("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions.contains(.tap(elementID: "p2")))
        #expect(!screen.actions.contains(.tap(elementID: "p1")), "never the upsell")
        #expect(trace == spotifyRecipe.steps.map { $0 == spotifyRecipe.steps[0] ? .openLink(id: "spotify_search", value: .literal("telugu songs")) : $0 })
        #expect(model.calls.count == 1)
    }

    @Test func ownedTaskThatStaysStuckStopsWithAClearReason() async {
        let model = ScriptedModel([])
        let loop = AgentLoop(model: model, screen: FakeScreen([.home, stuck]), maxNoEffect: 9)
        let outcome = await loop.run("play telugu songs on spotify")
        #expect(outcome == .uncertain("I got stuck in Spotify, and closing, scrolling and going back did not help."))
        #expect(model.calls.isEmpty, "recovery is all code")
    }
}

@Suite struct SubgoalTests {
    @Test func splitsAtActionVerbsOnly() {
        #expect(Subgoals.split("open settings and then play lofi beats on youtube") == ["open settings", "play lofi beats on youtube"])
        #expect(Subgoals.split("open my notes, add milk and eggs") == ["open my notes", "add milk and eggs"])
        #expect(Subgoals.split("play telugu songs on spotify then open settings") == ["play telugu songs on spotify", "open settings"])
        #expect(Subgoals.split("play rock and roll on spotify") == ["play rock and roll on spotify"])
        #expect(Subgoals.split("search for salt and pepper chicken") == ["search for salt and pepper chicken"])
        #expect(Subgoals.split("play and shuffle") == ["play and shuffle"], "a part needs at least two words")
    }

    func pipeline(_ model: any ChoiceModel, _ screen: FakeScreen, store: MemoryRecipeStore, telemetry: MemoryTelemetry) -> TaskPipeline {
        TaskPipeline(loop: AgentLoop(model: model, screen: screen, gate: Gate(answer: true)), classifier: TaskClassifier(),
                     store: store, telemetry: telemetry, installID: "test")
    }

    @Test func runsEachPartInOrderAndSavesARecipePerPart() async {
        let model = ScriptedModel([["next": "e7_tap"]])
        let store = MemoryRecipeStore(), telemetry = MemoryTelemetry(), events = EventBox()
        let screen = FakeScreen([.home, settingsHome, settingsHome, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let outcome = await pipeline(model, screen, store: store, telemetry: telemetry)
            .run("open settings and then play telugu songs on spotify") { events.add($0) }
        #expect(outcome == .completed("all 2 parts: “open settings”, then “play telugu songs on spotify”"))
        #expect(screen.actions.first == .openApp(bundleID: "com.apple.Preferences"))
        #expect(screen.actions.last == .tap(elementID: "e3"))
        #expect(Set(store.recipes.map(\.template)) == ["open settings", "play {s0} on spotify"])
        #expect(events.events.filter { if case .subgoal = $0 { true } else { false } }.count == 2)
        #expect(telemetry.records.first?.path == "kev > kev")
    }

    @Test func aStuckPartSaysWhatWasDoneAndWhereItStopped() async {
        let stuck = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [])
        let screen = FakeScreen([.home, settingsHome, settingsHome, stuck])
        let outcome = await pipeline(ScriptedModel([]), screen, store: MemoryRecipeStore(), telemetry: MemoryTelemetry())
            .run("open settings and then play telugu songs on spotify")
        guard case .uncertain(let message) = outcome else { Issue.record("expected a stop, got \(outcome)"); return }
        #expect(message.hasPrefix("I did “open settings”, but I stopped at “play telugu songs on spotify”."))
    }
}

/// Answers clarifying questions from a script; records what was asked.
final class ScriptedAsker: Asker, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String?]
    private var asked: [String] = []
    var questions: [String] { lock.withLock { asked } }
    init(_ answers: [String?]) { self.answers = answers }
    func ask(_ question: String, choices: [String]) async -> String? {
        lock.withLock {
            asked.append(question)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
    }
}

@Suite struct ClarifyTests {
    func check(_ text: String, on screen: ScreenSnapshot = .home) -> Clarification? {
        Clarifier.check(text, screen: screen, catalog: .standard)
    }

    @Test func asksForTheAppWithASafeGuess() throws {
        let need = try #require(check("play lofi beats"))
        #expect(need.question == "Which app should I use: Spotify, YouTube or Apple Music?")
        #expect(need.fallback == "Spotify")
        #expect(need.fill(need.normalize("youtube please")) == "play lofi beats on YouTube")
        #expect(check("watch cat videos")?.fallback == "YouTube")
    }

    @Test func asksWhatToPlayWithNoGuess() throws {
        let need = try #require(check("play on spotify"))
        #expect(need.question == "What should I play?")
        #expect(need.fallback == nil, "no safe guess for what to play")
        #expect(need.fill("arijit singh") == "play arijit singh on Spotify")
        #expect(check("play some music on youtube")?.question == "What should I play?")
    }

    @Test func noQuestionWhenNothingIsMissing() {
        #expect(check("play lofi beats on youtube") == nil)
        #expect(check("play telugu songs", on: spotifyResults) == nil, "the media app in front counts")
        #expect(check("open settings") == nil)
    }

    func pipeline(_ model: any ChoiceModel, _ screen: FakeScreen, asker: any Asker) -> TaskPipeline {
        TaskPipeline(loop: AgentLoop(model: model, screen: screen), classifier: TaskClassifier(), asker: asker)
    }

    @Test func answerRewritesTheRequest() async {
        let asker = ScriptedAsker(["YouTube"])
        let screen = FakeScreen([.home, .home, .home])
        _ = await pipeline(ScriptedModel([]), screen, asker: asker).run("play lofi beats")
        #expect(asker.questions == ["Which app should I use: Spotify, YouTube or Apple Music?"])
        #expect(screen.actions.first == .openURL(URL(string: "youtube://results?search_query=lofi%20beats")!))
    }

    @Test func noAnswerUsesTheGuessAndSaysSo() async {
        let screen = FakeScreen([.home, .home, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let outcome = await pipeline(ScriptedModel([["next": "e7_tap"]]), screen, asker: ScriptedAsker([nil])).run("play telugu songs")
        #expect(outcome == .completed("tap “Play” (nobody answered, so I used Spotify)"))
    }

    @Test func noAnswerAndNoSafeGuessStops() async {
        let screen = FakeScreen([.home])
        let outcome = await pipeline(ScriptedModel([]), screen, asker: ScriptedAsker([nil])).run("play on spotify")
        #expect(outcome == .uncertain("What should I play? Nobody answered, so I stopped."))
        #expect(screen.actions.isEmpty)
    }

    @Test func theNextCommandAnswersThePendingQuestion() async throws {
        let spoken = SpokenLog()
        let screen = FakeScreen([.home])
        let svc = AgentService(settings: ModelSettings(), speak: { spoken.add($0) }) { _, gate in
            TaskPipeline(loop: AgentLoop(model: ScriptedModel([]), screen: screen, gate: gate), classifier: TaskClassifier(),
                         maxAttempts: 1, asker: (gate as? any Asker) ?? NoAsker())
        }
        try await svc.run("play lofi beats")
        for _ in 0..<200 where await svc.current().pendingQuestion == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await svc.current().pendingQuestion == "Which app should I use: Spotify, YouTube or Apple Music?")
        #expect(spoken.items.first?.hasPrefix("Which app should I use") == true)
        try await svc.run("YouTube")   // an answer, not a new task
        await svc.wait()
        #expect(screen.actions.first == .openURL(URL(string: "youtube://results?search_query=lofi%20beats")!))
        #expect(await svc.current().command == "play lofi beats")
    }
}

@Suite struct LessonTests {
    let melodies = "tap “Telugu Melodies, Playlist”"
    let unavailable = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
        ScreenElement(id: "e1", role: .button, label: "Back"),
        ScreenElement(id: "e3", role: .staticText, label: "This playlist is not available in your country"),
    ])

    @Test func onlyTapsAreRememberedAndWorkingTapsAreForgiven() {
        let lessons = MemoryLessonStore()
        lessons.record(app: "com.spotify.client", summary: melodies, .deadEnd)
        lessons.record(app: "com.spotify.client", summary: "scroll down", .noEffect)
        lessons.record(app: "com.spotify.client", summary: "tap “Not now”", .noEffect)
        #expect(lessons.penalty(app: "com.spotify.client", summary: melodies) == 25)
        #expect(lessons.penalty(app: "com.google.ios.youtube", summary: melodies) == 0, "lessons are per app")
        #expect(lessons.count == 1, "scrolls and pop-up taps are not lessons")
        lessons.forgive(app: "com.spotify.client", summary: melodies)
        #expect(lessons.penalty(app: "com.spotify.client", summary: melodies) == 0)
    }

    @Test func badTapsDropOutOfMenusWhileOthersRemain() {
        let lessons = MemoryLessonStore()
        lessons.record(app: "a", summary: "tap “B”", .deadEnd)
        lessons.record(app: "a", summary: "tap “C”", .noEffect)
        let item = { (id: String) in ActionMenu.item(id, id, .tap(elementID: id), "tap “\(id)”", .tap(ElementMatch(role: .cell, label: id)), 1) }
        #expect([item("B"), item("C"), item("D")].ranked(by: lessons, app: "a").map(\.id) == ["D", "C"])
        #expect([item("B")].ranked(by: lessons, app: "a").map(\.id) == ["B"], "with no other choice the item stays")
    }

    @Test func deadEndIsLearnedAndKeptOutOfTheRecipe() async {
        let lessons = MemoryLessonStore()
        let model = ScriptedModel([["next": "e9_tap"], ["next": "e7_tap"]])
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, unavailable, unavailable, unavailable, unavailable,
                                 spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let (outcome, trace, _) = await AgentLoop(model: model, screen: screen, lessons: lessons).runTraced("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(lessons.penalty(app: "com.spotify.client", summary: melodies) == 25)
        #expect(trace == [.openLink(id: "spotify_search", value: .literal("telugu songs")), .tap(topHits), .tap(playButton)],
                "no detour in the recipe")
    }

    @Test func fileStoreKeepsLessons() {
        let url = tempURL("lessons.json")
        FileLessonStore(url: url).record(app: "a", summary: "tap “B”", .deadEnd)
        #expect(FileLessonStore(url: url).penalty(app: "a", summary: "tap “B”") == 25)
    }
}

@Suite struct MacLiveRunFixes {
    @Test func laterPartsInheritTheApp() {
        #expect(Subgoals.carryApp(["Open Spotify", "play some pop songs"], catalog: .mac) == ["Open Spotify", "play some pop songs on Spotify"])
        #expect(Subgoals.carryApp(["open settings", "play lofi beats on youtube"], catalog: .mac) == ["open settings", "play lofi beats on youtube"])
        #expect(Subgoals.carryApp(["open notes", "add milk"], catalog: .mac) == ["open notes", "add milk"], "only media and search verbs")
    }

    @Test func songTitlesKeepTheirFirstWords() {
        let q = { (text: String) in ParsedRequest(text, catalog: .mac).query }
        #expect(q("play I really want to stay at your house on youtube") == "I really want to stay at your house")
        #expect(q("play you belong with me on spotify") == "you belong with me")
        #expect(q("play a thousand years") == "a thousand years")
        #expect(q("I want to listen to lofi beats on spotify") == "lofi beats")
        #expect(q("can you search youtube for cat videos") == "cat videos")
    }

    let youtube = ParsedRequest("play i really want to stay at your house on youtube", catalog: .mac)
    let results = ScreenSnapshot(bundleID: "net.imput.helium", appName: "Helium", elements: [
        ScreenElement(id: "e1", role: .textField, label: "Address and search bar", value: "youtube.com/results"),
        ScreenElement(id: "e2", role: .link, label: "Home"),
        ScreenElement(id: "e3", role: .link, label: "I Really Want to Stay at Your House - Rosa Walton"),
        ScreenElement(id: "e4", role: .link, label: "Cyberpunk Edgerunners OST: I Really Want to Stay at Your House"),
        ScreenElement(id: "e5", role: .link, label: "Subscriptions"),
    ])

    @Test func youtubeIsAWebAppOnTheMac() {
        #expect(youtube.app?.bundleID == "youtube.web")
        guard case .act(let search) = PlayMediaPlaybook().next(youtube, screen: .home, progress: [], catalog: .mac) else {
            Issue.record("expected the search link"); return
        }
        #expect(search.action == .openURL(URL(string: "https://www.youtube.com/results?search_query=i%20really%20want%20to%20stay%20at%20your%20house")!))
    }

    @Test func webResultsAreTitleLinksAndPauseMeansPlaying() {
        let searched = ["open youtube_web for “i really want to stay at your house”"]
        guard case .choose(let items) = PlayMediaPlaybook().next(youtube, screen: results, progress: searched, catalog: .mac) else {
            Issue.record("expected a choice of videos"); return
        }
        #expect(Set(items.map(\.id)) == ["e3_tap", "e4_tap"], "titles only, no menu links")
        let playing = ScreenSnapshot(bundleID: "net.imput.helium", appName: "Helium", elements: [
            ScreenElement(id: "e1", role: .textField, label: "Address and search bar", value: "youtube.com/watch?v=abc"),
            ScreenElement(id: "e9", role: .button, label: "Pause (k)"),
        ])
        #expect(PlayMediaPlaybook().next(youtube, screen: playing, progress: searched, catalog: .mac) == .done)
        // A live Mac run: the browser's own media "Pause" (another tab playing) before Tappy did anything is not done.
        let otherTab = ScreenSnapshot(bundleID: "net.imput.helium", appName: "Helium", elements: [
            ScreenElement(id: "e1", role: .textField, label: "Address and search bar", value: "github.com"),
            ScreenElement(id: "e6", role: .button, label: "Pause"),
        ])
        #expect(PlayMediaPlaybook().next(youtube, screen: otherTab, progress: [], catalog: .mac) != .done)
        #expect(PlayMediaPlaybook().next(youtube, screen: otherTab, progress: searched, catalog: .mac) != .done, "not a video page")
        #expect(PlayMediaPlaybook().owns(youtube, screen: .home, catalog: .mac), "owned: only a Pause button can end it")
    }
}

/// Returns plans from a script; records the goals and contexts it was given.
final class ScriptedPlanner: Planner, @unchecked Sendable {
    let name = "scripted-planner"
    private let lock = NSLock()
    private var plans: [Plan?]
    private var seen: [PlanContext] = []
    var contexts: [PlanContext] { lock.withLock { seen } }
    init(_ plans: [Plan?]) { self.plans = plans }
    func plan(goal: String, context: PlanContext) async throws -> Plan {
        try lock.withLock {
            seen.append(context)
            guard !plans.isEmpty, let next = plans.removeFirst() else { throw ChoiceModelError.unavailable("planner down") }
            return next
        }
    }
}

@Suite struct PlannerTests {
    func routes(_ text: String, on screen: ScreenSnapshot = .home) -> Bool {
        PlanRouter.shouldPlan(text, screen: screen, playbooks: Playbooks.standard, catalog: .standard)
    }

    @Test func plannerOnlyForOpenEndedRequests() {
        #expect(!routes("play telugu songs on spotify"), "a playbook owns it: stay fast")
        #expect(!routes("open settings"))
        #expect(!routes("play lofi beats"), "a clarifying question settles it")
        #expect(routes("find something relaxing for me to study with"))
        #expect(routes("plan my trip from bangalore to mumbai"))
    }

    func pipeline(_ planner: ScriptedPlanner, _ model: any ChoiceModel, _ screen: FakeScreen) -> TaskPipeline {
        TaskPipeline(loop: AgentLoop(model: model, screen: screen), classifier: TaskClassifier(), maxAttempts: 1, planner: planner)
    }

    @Test func runsThePlanStepByStep() async {
        let planner = ScriptedPlanner([Plan(steps: ["open settings", "play telugu songs on spotify"])])
        let screen = FakeScreen([.home, .home, settingsHome, settingsHome, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let events = EventBox()
        let outcome = await pipeline(planner, ScriptedModel([["next": "e7_tap"]]), screen).run("find something fun to do") { events.add($0) }
        #expect(outcome == .completed("all 2 steps of the plan: “open settings”, then “play telugu songs on spotify”"))
        #expect(events.events.contains(.planned("open settings → play telugu songs on spotify")))
        #expect(planner.contexts.first?.apps.contains("Spotify") == true)
    }

    @Test func aFailedStepGetsANewPlanWithTheReason() async {
        let stuck = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [])
        let planner = ScriptedPlanner([Plan(steps: ["play telugu songs on spotify"]), Plan(steps: ["open spotify"])])
        let screen = FakeScreen([.home, .home, stuck])   // Spotify opens but stays empty
        let outcome = await pipeline(planner, ScriptedModel([]), screen).run("find something fun to do")
        #expect(planner.contexts.count == 2)
        #expect(planner.contexts[1].failed?.step == "play telugu songs on spotify")
        #expect(planner.contexts[1].failed?.reason.isEmpty == false)
        #expect(outcome == .completed("all 1 steps of the plan: “open spotify”"))
    }

    @Test func confirmStepStopsBeforeAnythingRisky() async {
        let planner = ScriptedPlanner([Plan(steps: ["open settings", "ask the user to confirm booking the 6 pm train"])])
        let screen = FakeScreen([.home, .home, settingsHome])
        let outcome = await pipeline(planner, ScriptedModel([]), screen).run("plan my trip to mumbai")
        #expect(outcome == .completed("I did “open settings”. Waiting for you: confirm booking the 6 pm train"))
    }

    @Test func plannerDownFallsBackToADirectRun() async {
        let events = EventBox()
        let screen = FakeScreen([.home, .home])
        _ = await pipeline(ScriptedPlanner([nil]), ScriptedModel([]), screen).run("find something fun to do") { events.add($0) }
        #expect(events.events.contains(.verified("planner unavailable, running the request directly")))
    }

    @Test func parsesPlansFromNoisyReplies() throws {
        let noisy = "<think>user wants music</think>\n```json\n{\"steps\": [\"open spotify\", \" play lofi on spotify \", \"\"]}\n```"
        #expect(try ChatPlanner.parse(noisy, maxSteps: 6) == Plan(steps: ["open spotify", "play lofi on spotify"]))
        #expect(throws: ChoiceModelError.self) { try ChatPlanner.parse("I cannot help", maxSteps: 6) }
    }

    @Test func replanPromptCarriesTheFailure() {
        let planner = ChatPlanner(baseURL: URL(string: "http://127.0.0.1:8011")!, model: "qwen")
        let messages = planner.prompt(goal: "g", context: PlanContext(apps: ["Spotify"], done: ["open spotify"],
                                                                      failed: ("play x on spotify", "stuck"), screen: "Spotify"))
        #expect(messages[0]["content"]?.contains("Use only these apps: Spotify.") == true)
        #expect(messages[1]["content"]?.contains("This step failed: “play x on spotify” (stuck).") == true)
    }
}

@Suite struct TraceTests {
    func decisions(_ log: MemoryTraceLog) -> [DecisionTrace] {
        log.lines.compactMap { if case .decision(let d) = $0 { d } else { nil } }
    }

    @Test func decisionsAreLabelledByWhatHappenedNext() async {
        let log = MemoryTraceLog()
        let unavailable = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
            ScreenElement(id: "e1", role: .button, label: "Back"), ScreenElement(id: "e3", role: .staticText, label: "Unavailable"),
        ])
        let model = ScriptedModel([["next": "e9_tap"], ["next": "e7_tap"]])
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, unavailable, unavailable, unavailable, unavailable,
                                 spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        _ = await AgentLoop(model: model, screen: screen, traces: log).runTraced("play telugu songs on spotify")
        let all = decisions(log)
        #expect(all.first { $0.summary == "tap “Telugu Melodies, Playlist”" }?.outcome == "deadEnd")
        #expect(all.first { $0.summary == "tap “Top Telugu Hits, Playlist”" }?.outcome == "progress")
        #expect(all.first { $0.summary == "tap “Top Telugu Hits, Playlist”" }?.source == "model")
        #expect(all.allSatisfy { $0.state["original_request"] == "play telugu songs on spotify" })
    }

    @Test func codeStepsBecomeTeacherLabelsWhenTheMenuHoldsThem() async {
        let log = MemoryTraceLog()
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        _ = await AgentLoop(model: ScriptedModel([["next": "e7_tap"]]), screen: screen, traces: log).runTraced("play telugu songs on spotify")
        let teacher = decisions(log).filter { $0.source == "playbook" }
        #expect(teacher.contains { $0.chosen == "link_spotify_search" && $0.outcome == "progress" }, "the search link is on the home menu")
    }

    @Test func plannerRunsAreLogged() async {
        let log = MemoryTraceLog()
        let planner = ScriptedPlanner([Plan(steps: ["open settings"])])
        let loop = AgentLoop(model: ScriptedModel([]), screen: FakeScreen([.home, .home, settingsHome]), traces: log)
        _ = await TaskPipeline(loop: loop, classifier: TaskClassifier(), planner: planner).run("find something fun to do")
        let plans = log.lines.compactMap { if case .plan(let p) = $0 { p } else { nil } }
        #expect(plans.count == 1)
        #expect(plans.first?.goal == "find something fun to do")
        #expect(plans.first?.plans == [["open settings"]])
        #expect(plans.first?.steps.map(\.outcome) == ["completed"])
        #expect(plans.first?.outcome == "completed")
    }

    @Test func traceLogRoundTrips() {
        let url = tempURL("traces.jsonl")
        let log = TraceLog(url: url)
        log.record(.plan(PlanTrace(goal: "g", planner: "p")))
        #expect(TraceLog(url: url).read().count == 1)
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

    @Test func returnInAChatStillAsks() async {
        let recipe = Recipe(template: "tell ravi {s0}", steps: [.submit(ElementMatch(role: .textField, label: "Message"))], taskClass: .needsReview)
        let screen = FakeScreen([chat])
        let result = await RecipeReplayer(screen: screen, gate: Gate(answer: false)).replay(RecipeMatch(recipe: recipe, slots: [:]))
        #expect(result == .declined("press Return in “Message”"))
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
            ["next": "e7_tap"],
        ])
        let store = MemoryRecipeStore(), telemetry = MemoryTelemetry()
        let screen = FakeScreen([.home, spotifyResults, spotifyResults, playlist, playlist, nowPlaying])
        let outcome = await pipeline(model, screen, store: store, telemetry: telemetry).run("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(store.recipes.map(\.template) == ["play {s0} on spotify"])
        #expect(store.recipes[0].steps == spotifyRecipe.steps)
        #expect(telemetry.records.map(\.path) == ["kev"])
    }

    @Test func hitReplaysWithNoModelCall() async {
        let model = ScriptedModel([])
        let store = MemoryRecipeStore([spotifyRecipe]), telemetry = MemoryTelemetry()
        let screen = FakeScreen([.home, spotifyResults, playlist, nowPlaying])
        let outcome = await pipeline(model, screen, store: store, telemetry: telemetry).run("play telugu songs on spotify")
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions == [.openURL(URL(string: "spotify:search:telugu%20songs")!), .tap(elementID: "e7"), .tap(elementID: "e3")])
        #expect(model.calls.isEmpty, "the playbook saw music playing, so no model check was needed")
        #expect(telemetry.records.map(\.path) == ["cache"])
        #expect(store.recipes[0].uses == 1)
    }

    @Test func divergenceHandsOverToKevWithProgress() async {
        let changed = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify",
                                     elements: spotifyResults.elements.filter { $0.id != "e7" })
        let model = ScriptedModel([["next": "e9_tap"]])
        let telemetry = MemoryTelemetry(), events = EventBox()
        let screen = FakeScreen([.home, changed, changed, playlist, playlist, nowPlaying])
        let outcome = await pipeline(model, screen, store: MemoryRecipeStore([spotifyRecipe]), telemetry: telemetry)
            .run("play telugu songs on spotify") { events.add($0) }
        #expect(outcome == .completed("tap “Play”"))
        #expect(screen.actions == [.openURL(URL(string: "spotify:search:telugu%20songs")!), .tap(elementID: "e9"), .tap(elementID: "e3")])
        #expect(model.calls[0].state["verified_progress"] == "open spotify_search for “telugu songs”")
        #expect(events.events.contains { if case .fellBack = $0 { true } else { false } })
        #expect(telemetry.records.map(\.path) == ["cache+kev"])
    }

    @Test func oneOffIsNeverCached() async {
        let model = ScriptedModel([["next": "open_com.apple.Preferences"], ["outcome": "complete"]])
        let store = MemoryRecipeStore()
        let outcome = await pipeline(model, FakeScreen([.home]), store: store).run("explain my settings")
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
        let model = ScriptedModel([["next": nil], ["next": nil], ["next": nil]])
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
