import Foundation
@testable import ComputahMobileCore

/// Answers each `choose` call from a script; records what it was asked.
final class ScriptedModel: ChoiceModel, @unchecked Sendable {
    let name = "scripted"
    private let lock = NSLock()
    private var script: [[String: String?]]
    private var recorded: [(state: [String: String], questions: [ChoiceQuestion])] = []
    var calls: [(state: [String: String], questions: [ChoiceQuestion])] { lock.withLock { recorded } }

    init(_ script: [[String: String?]]) { self.script = script }

    func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        try lock.withLock {
            recorded.append((state, questions))
            guard !script.isEmpty else { throw ChoiceModelError.unavailable("script exhausted") }
            let next = script.removeFirst()
            var result: [String: ChoiceAnswer] = [:]
            for question in questions {
                result[question.key] = ChoiceAnswer(choice: next[question.key] ?? nil, confidence: 0.9)
            }
            return result
        }
    }
}

struct FailingModel: ChoiceModel {
    let name = "failing"
    func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        throw ChoiceModelError.service(503)
    }
}

/// Serves screens in order (repeating the last) and records actions.
final class FakeScreen: ScreenDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var screens: [ScreenSnapshot]
    private var performed: [ScreenAction] = []
    var actions: [ScreenAction] { lock.withLock { performed } }

    init(_ screens: [ScreenSnapshot]) { self.screens = screens }

    func snapshot() async throws -> ScreenSnapshot {
        lock.withLock { screens.count > 1 ? screens.removeFirst() : screens[0] }
    }

    func perform(_ action: ScreenAction) async throws -> ActionReceipt {
        lock.withLock { performed.append(action) }
        return ActionReceipt(dispatched: true)
    }
}

struct Gate: ConfirmationGate {
    let answer: Bool
    func confirm(_ summary: String) async -> Bool { answer }
}

final class FakeTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(Int, String)]
    private var sentBodies: [[String: Any]] = []
    private var sentHeaders: [[String: String]] = []
    var bodies: [[String: Any]] { lock.withLock { sentBodies } }
    var headers: [[String: String]] { lock.withLock { sentHeaders } }
    var urls: [URL] = []

    init(_ responses: [(Int, String)]) { self.responses = responses }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try lock.withLock {
            if let body = request.httpBody { sentBodies.append(try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]) }
            sentHeaders.append(request.allHTTPHeaderFields ?? [:])
            urls.append(request.url!)
            let (status, body) = responses.removeFirst()
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

let spotifyResults = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
    ScreenElement(id: "e1", role: .searchField, label: "What do you want to listen to?", value: "telugu songs"),
    ScreenElement(id: "e2", role: .staticText, label: "Top results"),
    ScreenElement(id: "e7", role: .cell, label: "Top Telugu Hits, Playlist"),
    ScreenElement(id: "e9", role: .cell, label: "Telugu Melodies, Playlist"),
    ScreenElement(id: "e11", role: .secureTextField, label: "Password"),
    ScreenElement(id: "e12", role: .button, label: "Hidden", visible: false),
])

let playlist = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
    ScreenElement(id: "e3", role: .button, label: "Play"),
    ScreenElement(id: "e4", role: .button, label: "Shuffle"),
    ScreenElement(id: "e5", role: .button, label: "Buy Premium"),
])

let nowPlaying = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [
    ScreenElement(id: "e3", role: .button, label: "Pause"),
    ScreenElement(id: "e4", role: .staticText, label: "Now playing: Samajavaragamana"),
])

let spotifyHome = ScreenSnapshot(bundleID: "com.spotify.client", appName: "Spotify", elements: [])
let settingsHome = ScreenSnapshot(bundleID: "com.apple.Preferences", appName: "Settings", elements: [])
let chat = ScreenSnapshot(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", elements: [
    ScreenElement(id: "e1", role: .textField, label: "Message", value: "on my way"),
])
