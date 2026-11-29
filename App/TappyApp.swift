import SwiftUI
import ComputahMobileCore
import ComputahMobileKit

@main
struct TappyApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor @Observable
final class AgentModel {
    var status = AgentStatus()
    var draft = ""
    var transcript = ""
    var error: String?
    var listening = false
    var settings = SettingsStore.load()
    private let voice = VoiceInput()
    private var polling: Task<Void, Never>?

    var paired: Bool { SettingsStore.token != nil }

    func startPolling() {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                if let token = SettingsStore.token, let latest = try? await HandsClient(token: token).status() {
                    status = latest
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func stopPolling() { polling?.cancel() }

    func run(_ command: String) async {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        do {
            error = nil
            status = try await SettingsStore.connectedClient().run(command)
            draft = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    func toggleListening() async {
        if listening {
            await voice.stop()
            listening = false
            await run(transcript)
            return
        }
        transcript = ""
        do {
            try await voice.start { [weak self] text, _ in self?.transcript = text }
            listening = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    func confirm(_ approve: Bool) async {
        guard let token = SettingsStore.token else { return }
        status = (try? await HandsClient(token: token).confirm(approve)) ?? status
    }

    func cancel() async {
        guard let token = SettingsStore.token else { return }
        status = (try? await HandsClient(token: token).cancel()) ?? status
    }

    func saveSettings() { SettingsStore.save(settings) }
}

struct ContentView: View {
    @State private var model = AgentModel()
    @State private var showSettings = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if !model.paired {
                    Label("Hands isn't running. Start it from your Mac.", systemImage: "hand.raised.slash")
                        .font(.callout).foregroundStyle(.orange)
                }
                StatusCard(status: model.status)
                if let pending = model.status.pendingConfirmation {
                    VStack(spacing: 8) {
                        Text("Should I \(pending)?").font(.headline)
                        HStack {
                            Button("Don't") { Task { await model.confirm(false) } }.buttonStyle(.bordered)
                            Button("Yes, do it") { Task { await model.confirm(true) } }.buttonStyle(.borderedProminent)
                        }
                    }
                }
                if let question = model.status.pendingQuestion {
                    VStack(spacing: 4) {
                        Text(question).font(.headline)
                        Text("Type or say your answer below.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                List(Array(model.status.events.enumerated()), id: \.offset) { _, event in
                    Text(describe(event)).font(.callout.monospaced())
                }
                .listStyle(.plain)
                if let error = model.error { Text(error).font(.footnote).foregroundStyle(.red) }
                if model.listening { Text(model.transcript.isEmpty ? "Listening…" : model.transcript).italic() }
                HStack {
                    TextField("Play Telugu songs on Spotify", text: $model.draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.run(model.draft) } }
                    Button { Task { await model.toggleListening() } } label: {
                        Image(systemName: model.listening ? "stop.circle.fill" : "mic.circle.fill").font(.largeTitle)
                    }
                    .accessibilityLabel(model.listening ? "Stop listening and run" : "Speak a request")
                    if model.status.running {
                        Button { Task { await model.cancel() } } label: { Image(systemName: "xmark.circle").font(.largeTitle) }
                            .accessibilityLabel("Stop the current task")
                    }
                }
            }
            .padding()
            .navigationTitle("Tappy")
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") } }
            .sheet(isPresented: $showSettings) { SettingsView(model: model) }
        }
        .onChange(of: phase, initial: true) { _, phase in
            phase == .active ? model.startPolling() : model.stopPolling()
        }
    }

    func describe(_ event: AgentEvent) -> String {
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

struct StatusCard: View {
    let status: AgentStatus
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(status.command ?? "Say “Hey Siri, ask Tappy”").font(.title3.weight(.semibold))
            Text(status.running ? "Working…" : status.outcome?.spoken ?? "Ready")
                .foregroundStyle(.secondary)
            Text("Model: \(status.settings.rawValue)").font(.caption.monospaced()).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct SettingsView: View {
    @Bindable var model: AgentModel
    @State private var kevAddress = ""
    @State private var token = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Decision model") {
                    Picker("Model", selection: $model.settings.primary) {
                        Text("Kev 0.8B (your Mac)").tag(ModelSettings.Primary.kev)
                        Text("Jev (TypeSafe cloud, optional)").tag(ModelSettings.Primary.jev)
                        Text("On-device (Apple)").tag(ModelSettings.Primary.local)
                    }
                    if model.settings.primary == .jev {
                        SecureField("TypeSafe API key", text: Binding($model.settings.jevKey, replacingNilWith: ""))
                    }
                    if model.settings.primary == .kev {
                        TextField("http://192.168.1.20:8009", text: $kevAddress)
                            .keyboardType(.URL).textInputAutocapitalization(.never)
                    }
                    Toggle("Use on-device model if offline", isOn: $model.settings.localFallback)
                }
                Section("Pairing") {
                    if Pairing.readToken() != nil {
                        Label("Paired with Hands", systemImage: "checkmark.seal")
                    } else {
                        TextField("Token from the Hands console", text: $token).textInputAutocapitalization(.never)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                Button("Done") {
                    model.settings.kevURL = URL(string: kevAddress) ?? model.settings.kevURL
                    if !token.isEmpty { SettingsStore.token = token }
                    model.saveSettings()
                    dismiss()
                }
            }
            .onAppear { kevAddress = model.settings.kevURL?.absoluteString ?? "" }
        }
    }
}

extension Binding where Value == String {
    init(_ source: Binding<String?>, replacingNilWith fallback: String) {
        self.init(get: { source.wrappedValue ?? fallback }, set: { source.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
