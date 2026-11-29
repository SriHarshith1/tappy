import Foundation
import ComputahMobileCore

/// Runs Tappy's real pipeline with a live decision model against a simulated iPhone (SimPhone.swift), so Kev can be
/// tried without Xcode or a device.
///
///     KEV_URL=http://127.0.0.1:8009 swift run computah-sim "play telugu songs on spotify"   # one command, run twice
///     KEV_URL=http://127.0.0.1:8009 swift run computah-sim --bench                          # every scenario, scored

struct TerminalAsker: Asker {
    func ask(_ question: String, choices: [String]) async -> String? {
        print("  ? \(question) ", terminator: "")
        let line = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : line
    }
}

struct AskOnTerminal: ConfirmationGate {
    func confirm(_ summary: String) async -> Bool {
        print("  ? confirm: \(summary) [y/N] ", terminator: "")
        return readLine()?.lowercased().hasPrefix("y") == true
    }
}

let env = ProcessInfo.processInfo.environment
let arguments = Array(CommandLine.arguments.dropFirst())
let bench = arguments.first == "--bench"

/// Training traces, when TRACES is set: TRACES=build/traces.jsonl
let traceLog: TraceLog? = env["TRACES"].map { TraceLog(url: URL(fileURLWithPath: $0)) }

/// The planner (a local generative model), when PLANNER_URL is set: PLANNER_URL=http://127.0.0.1:8011
let planner: ChatPlanner? = env["PLANNER_URL"].flatMap(URL.init(string:)).map {
    ChatPlanner(baseURL: $0, model: env["PLANNER_MODEL"] ?? "mlx-community/Qwen3.5-4B-4bit")
}

if arguments.first == "--plan-file", arguments.count >= 4, arguments[2] == "--out" {
    // Teacher run for distillation: computah-sim --plan-file goals.jsonl --out plans.jsonl
    // Each line keeps the exact production prompt plus the plan, ready for mlx_lm.lora.
    guard let planner else { print("Set PLANNER_URL."); exit(2) }
    let lines = ((try? String(contentsOfFile: arguments[1], encoding: .utf8)) ?? "").split(separator: "\n")
    let out = FileManager.default.createFile(atPath: arguments[3], contents: nil) ? FileHandle(forWritingAtPath: arguments[3]) : nil
    var ok = 0, failed = 0
    let started = Date()
    for line in lines {
        guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String], let goal = row["goal"] else { continue }
        let context = PlanContext(apps: Catalog.standard.apps.map(\.name), screen: "Home Screen")
        do {
            let plan = try await planner.plan(goal: goal, context: context)
            let answer = String(decoding: try JSONSerialization.data(withJSONObject: ["steps": plan.steps]), as: UTF8.self)
            let record: [String: Any] = ["goal": goal, "category": row["category"] ?? "", "steps": plan.steps,
                                         "messages": planner.prompt(goal: goal, context: context) + [["role": "assistant", "content": answer]]]
            out?.write(try JSONSerialization.data(withJSONObject: record) + Data("\n".utf8))
            ok += 1
        } catch { failed += 1 }
    }
    print("planned \(ok), failed \(failed) in \(Int(Date().timeIntervalSince(started))) s")
    exit(0)
}

if arguments.first == "--plan" {
    // Just the plan: computah-sim --plan "find something relaxing to study with"
    guard let planner else { print("Set PLANNER_URL."); exit(2) }
    let goal = arguments.dropFirst().joined(separator: " ")
    let started = Date()
    do {
        let plan = try await planner.plan(goal: goal, context: PlanContext(apps: Catalog.standard.apps.map(\.name), screen: "Home Screen"))
        print(String(format: "%.1fs", Date().timeIntervalSince(started)), plan.steps.map { "“\($0)”" }.joined(separator: " → "))
    } catch { print("planner error: \(error)") }
    exit(0)
}

let client: SystemOneClient
if let kev = env["KEV_URL"].flatMap(URL.init(string:)) {
    client = .kev(baseURL: kev, apiKey: env["KEV_API_KEY"] ?? "local")
} else if let key = env["TYPESAFE_API_KEY"], !key.isEmpty {
    client = .jev(apiKey: key)
} else {
    FileHandle.standardError.write(Data("Set KEV_URL (or TYPESAFE_API_KEY).\n".utf8))
    exit(2)
}

func describe(_ event: AgentEvent) -> String? {
    switch event {
    case .classified(let s): "classify \(s)"
    case .replaying(let s): "cache    \(s)"
    case .fellBack(let s): "fallback \(s)"
    case .retrying(let n): "retry    try \(n)"
    case .subgoal(let s): "part     \(s)"
    case .asking(let s): "ask      \(s)"
    case .planned(let s): "plan     \(s)"
    case .observing(let s): "observe  \(s)"
    case .decided(let s): "decide   \(s)"
    case .awaitingConfirmation(let s): "confirm  \(s)"
    case .acted(let s): "act      \(s)"
    case .verified(let s): "verify   \(s)"
    case .finished: nil
    }
}

struct Result {
    let outcome: AgentOutcome
    let ok: Bool
    let steps: Int
    let modelCalls: Int
    let seconds: Double
    let path: String
}

func run(_ scenario: Scenario, store: MemoryRecipeStore?, lessons: MemoryLessonStore = MemoryLessonStore(), verbose: Bool) async -> Result {
    let phone = SimPhone(scenario.options)
    let model = CountingModel(client)
    let telemetry = TelemetryQueue(url: FileManager.default.temporaryDirectory.appending(path: "tappy-sim-\(UUID().uuidString).jsonl"))
    let loop = AgentLoop(model: model, screen: phone, gate: AskOnTerminal(), lessons: lessons, traces: traceLog)
    let acted = Counter()
    let started = Date()
    let asker: any Asker = scenario.answers.isEmpty && !bench ? TerminalAsker() : SimAsker(scenario.answers)
    let outcome = await TaskPipeline(loop: loop, store: store, telemetry: telemetry, installID: "sim", asker: asker, planner: planner)
        .run(scenario.command) { event in
        if case .acted = event { acted.add() }
        if verbose, let line = describe(event) { print("  " + line) }
    }
    let stopped = if case .uncertain = outcome { true } else { false }
    let said = scenario.outcomeContains.map { outcome.spoken.contains($0) } ?? true
    let ok = (scenario.expectsStop ? stopped && scenario.success(phone) : scenario.success(phone)) && said
    return Result(outcome: outcome, ok: ok, steps: acted.value, modelCalls: model.calls,
                  seconds: Date().timeIntervalSince(started), path: telemetry.pending().last?.path ?? "?")
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
}

func report(_ name: String, _ r: Result, ok: Bool) {
    print(name.padding(toLength: 22, withPad: " ", startingAt: 0), ok ? "PASS " : "FAIL ", " ",
          String(r.steps).padding(toLength: 4, withPad: " ", startingAt: 0), String(r.modelCalls).padding(toLength: 5, withPad: " ", startingAt: 0),
          String(format: "%4.1fs", r.seconds), " ", r.path.padding(toLength: 10, withPad: " ", startingAt: 0), String(r.outcome.spoken.prefix(60)))
}

if bench {
    print("model: \(client.name)" + (planner.map { ", planner: \($0.name)" } ?? ", no planner"))
    print(String(repeating: "-", count: 96))
    print("scenario".padding(toLength: 22, withPad: " ", startingAt: 0), "result ", "steps", "model", " time ", "path      ", "outcome")
    var passed = 0, counted = 0
    for scenario in Scenario.all {
        let r = await run(scenario, store: MemoryRecipeStore(), verbose: false)
        let later = scenario.future || (scenario.needsPlanner && planner == nil)
        if !later { counted += 1; if r.ok { passed += 1 } }
        let mark = r.ok ? "PASS " : (later ? "later" : "FAIL ")
        print(scenario.name.padding(toLength: 22, withPad: " ", startingAt: 0), mark, " ", String(r.steps).padding(toLength: 4, withPad: " ", startingAt: 0),
              String(r.modelCalls).padding(toLength: 5, withPad: " ", startingAt: 0), String(format: "%4.1fs", r.seconds), " ",
              r.path.padding(toLength: 10, withPad: " ", startingAt: 0), String(r.outcome.spoken.prefix(60)))
    }
    // The same task twice on one recipe store: the second run should replay with no model calls.
    let store = MemoryRecipeStore()
    _ = await run(Scenario.all[0], store: store, verbose: false)
    let replay = await run(Scenario.all[0], store: store, verbose: false)
    counted += 1; if replay.ok && replay.modelCalls <= 1 { passed += 1 }
    report("recipe replay", replay, ok: replay.ok && replay.modelCalls <= 1)
    // Lessons: the dead end again with no recipe, but with what the first run learned. It should skip the broken result.
    let deadEnd = Scenario.all.first { $0.name == "dead end, first time" }!
    let lessons = MemoryLessonStore()
    let first = await run(deadEnd, store: nil, lessons: lessons, verbose: false)
    let learned = await run(deadEnd, store: nil, lessons: lessons, verbose: false)
    counted += 1; if learned.ok && learned.steps < first.steps { passed += 1 }
    report("dead end, learned", learned, ok: learned.ok && learned.steps < first.steps)
    print("  (dead end: \(first.steps) steps the first time, \(learned.steps) after learning)")
    print(String(repeating: "-", count: 96))
    print("score: \(passed)/\(counted) (scenarios marked \"later\" are for a later plan step)")
    exit(passed == counted ? 0 : 1)
} else {
    let command = arguments.isEmpty ? "play telugu songs on spotify" : arguments.joined(separator: " ")
    print("model: \(client.name) — \"\(command)\"")
    let scenario = Scenario(name: "cli", command: command) { $0.playing != nil }
    let store = MemoryRecipeStore()
    for round in 1...2 {
        let r = await run(scenario, store: store, verbose: true)
        print("run \(round) [\(r.path)]: \(r.outcome.spoken)  (\(String(format: "%.1f", r.seconds))s, model calls \(r.modelCalls), playing=\(r.ok))")
        if !r.ok { break }
    }
}
