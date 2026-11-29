#if os(macOS)
import AppKit
import ApplicationServices
import AVFoundation
import ComputahMobileCore
import SwiftUI

/// Tappy for the Mac: a menu-bar app. Talk (button or ⌥Space), Whisper turns speech into text, and Tappy's pipeline
/// works on the app you were using, through the Accessibility API. Kev 0.8B decides; it runs locally on this Mac.
@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count {
            // Test speech to text with a file: TappyMac --transcribe clip.wav
            let path = args[i + 1]
            Task {
                do {
                    let samples = try AudioLoader.samples(path)
                    print(try await Transcriber().transcribe(samples))
                    exit(0)
                } catch { print("error: \(error)"); exit(1) }
            }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--roles"), i + 1 < args.count {
            // Debug: count every accessibility role in a running app's windows (no labels printed).
            guard MacScreenDriver.trusted, let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[i + 1]).first else {
                print("not trusted or not running"); exit(2)
            }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 1.0)
            var counts: [String: Int] = [:]
            var queue = MacScreenDriver.elements(ax, kAXWindowsAttribute).map { ($0, 0) }
            print("windows: \(queue.count)")
            var seen = 0
            while !queue.isEmpty, seen < 20_000 {
                let (node, depth) = queue.removeFirst(); seen += 1
                counts[(MacScreenDriver.value(node, kAXRoleAttribute) as String?) ?? "?", default: 0] += 1
                if depth < 60 { queue += MacScreenDriver.elements(node, kAXChildrenAttribute).map { ($0, depth + 1) } }
            }
            print("nodes: \(seen)", counts.sorted { $0.value > $1.value }.prefix(14).map { "\($0.key):\($0.value)" }.joined(separator: " "))
            exit(0)
        } else if let i = args.firstIndex(of: "--run"), i + 1 < args.count {
            // Headless test: Tappy --run "play lofi beats on youtube". Same pipeline as the app; every confirmation is declined.
            let command = args[(i + 1)...].joined(separator: " ")
            Task {
                guard MacScreenDriver.trusted else { print("no Accessibility permission for this process"); exit(2) }
                let support = AppModel.support
                let loop = AgentLoop(model: SystemOneClient.kev(baseURL: URL(string: "http://127.0.0.1:8009")!), screen: MacScreenDriver(),
                                     catalog: .mac, gate: DeclineAndSay(), maxActionOptions: 64,
                                     lessons: FileLessonStore(url: support.appending(path: "lessons.json")),
                                     traces: TraceLog(url: support.appending(path: "traces.jsonl")))
                let pipeline = TaskPipeline(loop: loop, store: FileRecipeStore(url: support.appending(path: "recipes.json")),
                                            planner: ChatPlanner(baseURL: URL(string: "http://127.0.0.1:8011")!,
                                                                 model: "mlx-community/Qwen3.5-4B-4bit"))
                let started = Date()
                let outcome = await pipeline.run(command) { event in
                    if case .finished = event { return }
                    print("  " + PanelView.describeEvent(event))
                }
                print(String(format: "→ %@  (%.1f s)", outcome.spoken, Date().timeIntervalSince(started)))
                exit(0)
            }
            dispatchMain()
        } else if args.contains("--dump") {
            // Test Accessibility: TappyMac --dump prints what Tappy sees in the front app.
            Task {
                guard MacScreenDriver.trusted else { print("no Accessibility permission for this process"); exit(2) }
                let driver = MacScreenDriver()
                if let i = args.firstIndex(of: "--dump"), i + 1 < args.count { driver.pinned = args[i + 1] }
                guard let snapshot = try? await driver.snapshot() else { print("could not read the screen"); exit(1) }
                print("\(snapshot.appName) (\(snapshot.bundleID)): \(snapshot.elements.count) elements")
                for e in snapshot.elements.prefix(ProcessInfo.processInfo.environment["DUMP_ALL"] == nil ? 40 : 10_000) { print("  \(e.id) \(e.role.rawValue) “\(e.label)”\(e.value.isEmpty ? "" : " = \(e.value)")") }
                exit(0)
            }
            dispatchMain()
        } else {
            TappyMacApp.main()
        }
    }
}

/// Headless runs never approve anything risky: they say what they would ask, and decline.
struct DeclineAndSay: ConfirmationGate {
    func confirm(_ summary: String) async -> Bool {
        print("  (would ask you: \(summary) — declined in a test run)")
        return false
    }
}

enum AudioLoader {
    /// Any audio file → 16 kHz mono floats.
    static func samples(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: input)
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

struct TappyMacApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            Image(systemName: model.listening ? "waveform.circle.fill" : "cursorarrow.rays")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor @Observable
final class AppModel {
    var status = AgentStatus()
    var listening = false
    var transcribing = false
    var heard = ""
    var draft = ""
    var whisper = "not loaded"
    var kevUp = false
    var plannerUp = false
    var plannerURL = UserDefaults.standard.string(forKey: "plannerURL") ?? "http://127.0.0.1:8011"
    var trusted = MacScreenDriver.trusted
    var kevURL = UserDefaults.standard.string(forKey: "kevURL") ?? "http://127.0.0.1:8009"

    private let recorder = Recorder()
    private let transcriber = Transcriber()
    private let voice = AVSpeechSynthesizer()
    private var kev: Process?
    private var plannerProcess: Process?
    private let driver = MacScreenDriver()
    private var service: AgentService!
    private var hotkey: Any?

    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Tappy")
    }

    init() {
        let support = Self.support
        let recipes = FileRecipeStore(url: support.appending(path: "recipes.json"))
        let lessons = FileLessonStore(url: support.appending(path: "lessons.json"))
        let traces = TraceLog(url: support.appending(path: "traces.jsonl"))   // local training data, never uploaded
        let telemetry = TelemetryQueue(url: support.appending(path: "telemetry.jsonl"))
        let installID = InstallID.load(at: support.appending(path: "install-id"))
        let driver = self.driver
        let plannerURL = URL(string: self.plannerURL)
        service = AgentService(settings: ModelSettings(primary: .kev, kevURL: URL(string: kevURL)),
                               speak: { [weak self] text in Task { @MainActor in self?.say(text) } }) { settings, gate in
            let client = SystemOneClient.kev(baseURL: settings.kevURL ?? URL(string: "http://127.0.0.1:8009")!)
            let loop = AgentLoop(model: client, screen: driver, catalog: .mac, gate: gate, maxActionOptions: 64, lessons: lessons,
                                 traces: traces)
            // The planner (Qwen3.5-4B, local) handles open-ended requests; if it is not running, requests run directly.
            let planner = plannerURL.map { ChatPlanner(baseURL: $0, model: "mlx-community/Qwen3.5-4B-4bit") }
            return TaskPipeline(loop: loop, store: recipes, telemetry: telemetry, installID: installID,
                                asker: (gate as? any Asker) ?? NoAsker(), planner: planner)
        }
        hotkey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // ⌥Space toggles listening from any app (needs Accessibility permission).
            guard event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .option else { return }
            Task { @MainActor in self?.toggleListening() }
        }
        Task { await poll() }
    }

    // MARK: Voice

    func toggleListening() {
        if listening { finishListening() } else { startListening() }
    }

    func startListening() {
        Task {
            guard await Recorder.permission() else { heard = "Microphone access is off (System Settings › Privacy › Microphone)."; return }
            do { try recorder.start(); listening = true } catch { heard = "Mic error: \(error.localizedDescription)" }
        }
    }

    func finishListening() {
        let samples = recorder.stop()
        listening = false
        transcribing = true
        Task {
            defer { transcribing = false }
            do {
                whisper = await transcriber.ready ? "ready" : "loading Whisper small.en…"
                let text = try await transcriber.transcribe(samples)
                whisper = "ready"
                heard = text.isEmpty ? "(nothing heard)" : text
                if !text.isEmpty { run(text) }
            } catch { whisper = "error: \(error.localizedDescription)" }
        }
    }

    func loadWhisper() {
        whisper = "downloading Whisper small.en (218 MB)…"
        Task {
            do { try await transcriber.load(); whisper = "ready" } catch { whisper = "error: \(error.localizedDescription)" }
        }
    }

    // MARK: Tasks

    func run(_ text: String) {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        draft = ""
        Task {
            do { try await service.run(command) } catch { heard = "Could not start: \(error.localizedDescription)" }
        }
    }

    func confirm(_ yes: Bool) { Task { _ = await service.answer(yes) } }
    func stop() { Task { await service.cancel() } }

    func say(_ text: String) {
        voice.stopSpeaking(at: .immediate)
        voice.speak(AVSpeechUtterance(string: text))
    }

    // MARK: Setup

    func askForAccessibility() { MacScreenDriver.requestTrust() }

    func saveKevURL() {
        UserDefaults.standard.set(kevURL, forKey: "kevURL")
        Task { await service.configure(ModelSettings(primary: .kev, kevURL: URL(string: kevURL))) }
    }

    /// Starts the planner (Qwen3.5-4B, 4-bit, Apache 2.0) with mlx_lm from Kev's environment, offline, on this Mac only.
    func startPlanner() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/computah/kev")
        let python = dir.appending(path: ".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            heard = "The planner needs Kev's environment. Run scripts/serve-kev.sh once from the Tappy repo."
            return
        }
        plannerProcess = launch(python, ["-m", "mlx_lm.server", "--model", "mlx-community/Qwen3.5-4B-4bit",
                                         "--host", "127.0.0.1", "--port", "8011"], in: dir, log: "planner.log")
        if plannerProcess != nil { heard = "Starting the planner (Qwen3.5-4B)…" }
    }

    private func launch(_ executable: URL, _ arguments: [String], in dir: URL, log name: String) -> Process? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"
        process.environment = env
        let log = Self.support.appending(path: name)
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: log) { process.standardOutput = handle; process.standardError = handle }
        do { try process.run(); return process } catch { heard = "Could not start: \(error.localizedDescription)"; return nil }
    }

    /// Starts Kev 0.8B from the clone scripts/serve-kev.sh made (~/.cache/computah/kev), offline, on this Mac only.
    func startKev() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/computah/kev")
        let python = dir.appending(path: ".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            heard = "Kev is not set up. Run scripts/serve-kev.sh once from the Tappy repo."
            return
        }
        kev = launch(python, ["-m", "kev.serve", "--run", "jaredpalmer/kev-0.8b", "--host", "127.0.0.1", "--port", "8009"],
                     in: dir, log: "kev.log")
        if kev != nil { heard = "Starting Kev 0.8B…" }
    }

    func quit() {
        kev?.terminate()
        plannerProcess?.terminate()
        NSApp.terminate(nil)
    }

    private func poll() async {
        var tick = 0
        while true {
            status = await service.current()
            trusted = MacScreenDriver.trusted
            if tick % 10 == 0 {
                kevUp = await Self.kevHealthy(kevURL)
                plannerUp = await Self.kevHealthy(plannerURL)   // mlx_lm.server also answers GET /v1/models
            }
            tick += 1
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    static func kevHealthy(_ base: String) async -> Bool {
        guard let url = URL(string: base)?.appending(path: "v1/models") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

struct PanelView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tappy").font(.title2.bold())
                Spacer()
                Button(model.status.running ? "Stop" : "") { model.stop() }.opacity(model.status.running ? 1 : 0)
            }
            if !model.trusted || !model.kevUp || !model.plannerUp || model.whisper != "ready" { setup }

            Button { model.toggleListening() } label: {
                Label(model.listening ? "Stop and run" : model.transcribing ? "Listening done…" : "Talk  (⌥Space)",
                      systemImage: model.listening ? "stop.circle.fill" : "mic.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large).buttonStyle(.borderedProminent).disabled(model.transcribing)

            HStack {
                TextField("or type: play telugu songs on spotify", text: $model.draft).onSubmit { model.run(model.draft) }
                Button("Run") { model.run(model.draft) }.disabled(model.draft.isEmpty)
            }
            if !model.heard.isEmpty { Text("Heard: \(model.heard)").font(.callout).foregroundStyle(.secondary) }

            if let pending = model.status.pendingConfirmation {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Should I \(pending)?").font(.headline)
                    HStack {
                        Button("Don't") { model.confirm(false) }
                        Button("Yes, do it") { model.confirm(true) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            if let question = model.status.pendingQuestion {
                VStack(alignment: .leading, spacing: 2) {
                    Text(question).font(.headline)
                    Text("Talk or type your answer.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let outcome = model.status.outcome, !model.status.running {
                Text(outcome.spoken).font(.callout.weight(.medium))
            }
            if !model.status.events.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.status.events.suffix(6).enumerated()), id: \.offset) { _, event in
                        Text(describe(event)).font(.caption.monospaced()).lineLimit(1)
                    }
                }
            }
            Divider()
            HStack {
                Text("Whisper (MIT) · Kev 0.8B · Qwen3.5-4B (Apache 2.0)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { model.quit() }.font(.caption)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    var setup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Setup").font(.headline)
            HStack {
                check(model.trusted)
                Text("Accessibility (to read and click apps)").font(.caption)
                Spacer()
                if !model.trusted { Button("Allow") { model.askForAccessibility() }.font(.caption) }
            }
            HStack {
                check(model.whisper == "ready")
                Text("Speech: Whisper small.en — \(model.whisper)").font(.caption).lineLimit(2)
                Spacer()
                if model.whisper == "not loaded" { Button("Download 218 MB") { model.loadWhisper() }.font(.caption) }
            }
            HStack {
                check(model.kevUp)
                Text("Decision model: Kev 0.8B at \(model.kevURL)").font(.caption).lineLimit(2)
                Spacer()
                if !model.kevUp { Button("Start Kev") { model.startKev() }.font(.caption) }
            }
            HStack {
                check(model.plannerUp)
                Text("Planner: Qwen3.5-4B (optional, for open-ended asks)").font(.caption).lineLimit(2)
                Spacer()
                if !model.plannerUp { Button("Start planner") { model.startPlanner() }.font(.caption) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
    }

    func check(_ ok: Bool) -> some View {
        Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? Color.green : Color.secondary)
    }

    func describe(_ event: AgentEvent) -> String { Self.describeEvent(event) }

    static func describeEvent(_ event: AgentEvent) -> String {
        switch event {
        case .observing(let app): "look  · \(app)"
        case .decided(let s): "pick  · \(s)"
        case .awaitingConfirmation(let s): "ask   · \(s)"
        case .acted(let s): "did   · \(s)"
        case .verified(let s): "check · \(s)"
        case .classified(let s): "sort  · \(s)"
        case .replaying(let s): "cache · \(s)"
        case .fellBack(let s): "kev   · \(s)"
        case .retrying(let n): "retry · try \(n)"
        case .subgoal(let s): "part  · \(s)"
        case .asking(let s): "ask   · \(s)"
        case .planned(let s): "plan  · \(s)"
        case .finished(let o): "end   · \(o.spoken)"
        }
    }
}
#else
@main enum Entry { static func main() {} }   // Tappy for the Mac builds only on macOS.
#endif
