import XCTest
import ComputahMobileCore
import ComputahMobileKit

/// Hands: a UI-test "test" that never ends. It serves the Hands API on 127.0.0.1:8100 and runs Computah's loop.
/// Start it from a Mac with `scripts/start-hands.sh`; it keeps running on the phone until the phone restarts.
final class HandsRunner: XCTestCase {
    @MainActor
    func testServe() async throws {
        executionTimeAllowance = 60 * 60 * 24 * 30
        let env = ProcessInfo.processInfo.environment
        let token = (try? Pairing.ensureToken()) ?? env["COMPUTAH_TOKEN"] ?? ""
        XCTAssertGreaterThanOrEqual(token.count, 16, "No App Group container; pass TEST_RUNNER_COMPUTAH_TOKEN")

        let settings = ModelSettings(
            primary: ModelSettings.Primary(rawValue: env["COMPUTAH_MODEL"] ?? "") ?? (env["KEV_URL"] != nil ? .kev : .jev),
            jevKey: env["TYPESAFE_API_KEY"], kevURL: env["KEV_URL"].flatMap(URL.init(string:)))
        let speaker = Speaker()
        let driver = XCUIScreenDriver(catalog: .standard)
        let service = AgentService(settings: settings, speak: { speaker.say($0) }) { settings, gate in
            AgentLoop(model: try ModelFactory.make(settings), screen: driver, gate: gate,
                      maxActionOptions: settings.primary == .jev ? 160 : 64)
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
