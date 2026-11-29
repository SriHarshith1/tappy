import XCTest
import ComputahMobileCore
import ComputahMobileKit

/// Hands: a UI-test "test" that never ends. It serves the Hands API on 127.0.0.1:8100 and runs Tappy's loop.
/// Start it from a Mac with `scripts/start-hands.sh`; it keeps running on the phone until the phone restarts.
final class HandsRunner: XCTestCase {
    @MainActor
    func testServe() async throws {
        executionTimeAllowance = 60 * 60 * 24 * 30
        let env = ProcessInfo.processInfo.environment
        let token = (try? Pairing.ensureToken()) ?? env["COMPUTAH_TOKEN"] ?? ""
        XCTAssertGreaterThanOrEqual(token.count, 16, "No App Group container; pass TEST_RUNNER_COMPUTAH_TOKEN")

        let settings = ModelSettings(
            primary: ModelSettings.Primary(rawValue: env["COMPUTAH_MODEL"] ?? "") ?? .kev,
            jevKey: env["TYPESAFE_API_KEY"], kevURL: env["KEV_URL"].flatMap(URL.init(string:)))
        let speaker = Speaker()
        let driver = XCUIScreenDriver(catalog: .standard)
        // Recipes, the telemetry queue and the install ID live in the App Group container next to the token.
        let container = Pairing.container
        let recipes = FileRecipeStore(url: container.appending(path: "recipes.json"))
        let lessons = FileLessonStore(url: container.appending(path: "lessons.json"))
        let traces = TraceLog(url: container.appending(path: "traces.jsonl"))   // local training data, never uploaded
        let queue = TelemetryQueue(url: container.appending(path: "telemetry.jsonl"))
        let installID = InstallID.load(at: container.appending(path: "install-id"))
        let service = AgentService(settings: settings, speak: { speaker.say($0) }) { settings, gate in
            let loop = AgentLoop(model: try ModelFactory.make(settings), screen: driver, gate: gate,
                                 maxActionOptions: settings.primary == .jev ? 160 : 64, lessons: lessons,
                                 traces: traces)
            return TaskPipeline(loop: loop, store: recipes, telemetry: queue, installID: installID,
                                asker: (gate as? any Asker) ?? NoAsker())
        }
        // Upload is opt-in: only with a Supabase project URL and publishable key configured.
        if let project = env["COMPUTAH_SUPABASE_URL"].flatMap(URL.init(string:)),
           let key = env["COMPUTAH_SUPABASE_PUBLISHABLE_KEY"], key.hasPrefix("sb_publishable_") {
            let uploader = TelemetryUploader.supabase(projectURL: project, publishableKey: key, queue: queue)
            Task.detached {
                while !Task.isCancelled {
                    _ = try? await uploader.flush()
                    try? await Task.sleep(for: .seconds(300))
                }
            }
        }
        let server = HandsServer(router: HandsRouter(service: service, token: token))
        try server.start()
        speaker.say("Hands is ready.")
        print("HANDS READY on 127.0.0.1:\(HandsRouter.port) token=\(token)")

        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(60))
        }
        server.stop()
    }
}
