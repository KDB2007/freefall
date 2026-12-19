import AppKit
import FreefallCore

/// Options shared by the debug modes (`--bench`, `--dry-run`, `--run-task`, `--list-models`).
struct DebugOptions {
    /// The flags that start a debug mode instead of the app. They read the screen, act on it, use saved
    /// keys or write files, so only debug builds accept them (see `AppDelegate`).
    static let modeFlags = ["--bench", "--list-models", "--dry-run", "--run-task", "--dump-screen", "--panel-snapshot"]

    /// `--model <id>`: "haiku" / "sonnet" / "opus" or "<preset>/<model>" (e.g. "openrouter/moonshotai/kimi-k3").
    var modelID: String?
    /// `--base-url <url>`: replaces the provider's base URL for API models.
    var baseURL: URL?
    /// Set when `--base-url` was given but isn't an http(s) URL.
    var problem: String?

    init(arguments: [String]) {
        modelID = Self.value(after: "--model", in: arguments)
        if let raw = Self.value(after: "--base-url", in: arguments) {
            baseURL = AppSettings.parseBaseURL(raw)
            if baseURL == nil { problem = "--base-url needs an http:// or https:// URL, got \(raw)" }
        }
    }

    /// The argument after `flag`, unless it is missing or another flag.
    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        let value = arguments[i + 1]
        return value.hasPrefix("--") ? nil : value
    }

    /// The key to use for a provider: the environment override, else the Keychain. With `--base-url` only the
    /// environment variable counts: a saved key is never sent to a server named on the command line.
    @MainActor
    static func apiKey(for preset: ModelPreset, baseURL: URL?) -> String {
        let keys = APIKeyStore.shared
        if let env = keys.environmentKey(for: preset.id) { return env }
        return baseURL == nil ? keys.key(for: preset.id) : ""
    }

    /// The configuration for an API model id with its key (see `apiKey(for:baseURL:)`), or an
    /// explanation of what is missing. nil config and nil problem = a Claude Code model.
    @MainActor
    static func apiConfig(for modelID: String, baseURL: URL?, settings: AppSettings) -> (config: HTTPModelConfig?, problem: String?) {
        guard let preset = ModelChoice.apiPreset(for: modelID) else {
            if modelID.contains("/") {
                let known = ModelPreset.all.map(\.id).joined(separator: ", ")
                return (nil, "unknown provider in \(modelID). Use <provider>/<model> with one of: \(known)")
            }
            return (nil, nil)
        }
        guard let config = settings.apiModelConfig(for: modelID, apiKey: apiKey(for: preset, baseURL: baseURL),
                                                   baseURLOverride: baseURL) else {
            return (nil, "no configuration for \(modelID)")
        }
        if baseURL == nil, settings.needsBaseURL(preset) {
            return (nil, "\(preset.title) needs a base URL: save it in Settings or pass --base-url <url>")
        }
        if config.requiresAPIKey, config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let variable = APIKeyStore.environmentVariable(for: preset.id)
            if baseURL != nil {
                return (nil, "--base-url never uses a saved key: set \(variable) for this run")
            }
            return (nil, "no \(preset.title) API key (save it in Settings, or set \(variable))")
        }
        if let problem = config.validationError() {
            return (nil, problem.errorDescription ?? "invalid configuration")
        }
        return (config, nil)
    }
}

/// `Freefall --list-models <preset id | model id> [--base-url <url>]`: prints the models the provider
/// offers (the list behind Settings' "Refresh models"), one per line. With `--base-url` only the key from
/// the environment is sent.
@MainActor
enum ModelListing {
    static func run(arguments: [String], settings: AppSettings) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let options = DebugOptions(arguments: arguments)
        if let problem = options.problem {
            print(problem)
            return 2
        }
        let target = DebugOptions.value(after: "--list-models", in: arguments) ?? settings.model
        let presetID = target.split(separator: "/", maxSplits: 1).first.map(String.init) ?? target
        guard let preset = ModelPreset.preset(id: presetID), preset.backend != .claudeCode else {
            print("Unknown provider \(presetID). Providers: \(ModelPreset.all.map(\.id).joined(separator: ", "))")
            return 2
        }
        let model = target.contains("/") ? ModelChoice.apiModel(for: target) : settings.lastModel(for: preset)
        guard let config = settings.apiModelConfig(for: ModelChoice.apiID(preset: preset, model: model),
                                                   apiKey: DebugOptions.apiKey(for: preset, baseURL: options.baseURL),
                                                   baseURLOverride: options.baseURL) else { return 2 }
        do {
            let names = preset.backend == .openCode
                ? try await OpenCodeCLI.listModels()
                : try await HTTPModelSession.listModels(config, modelsURL: options.baseURL == nil ? preset.modelsURL : nil)
            print("\(names.count) models from \(config.providerName) (\(config.baseURL.absoluteString)):")
            names.forEach { print($0) }
            return 0
        } catch {
            print("error: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return 1
        }
    }
}

/// `Freefall --run-task "<instruction>" [--model <id>] [--base-url <url>]`: runs ONE real task end to end
/// with the app's normal wiring (perception, the model, real clicks and typing), prints every action as it
/// runs and everything the agent says, declines every confirmation, and exits once the agent is idle
/// (or after 120 s). Pressing Escape twice, or moving the mouse or typing, stops it (as in the app; key
/// presses need the Accessibility permission for the process running it).
/// Exit codes: 0 = finished, 1 = the agent reported an error, 2 = bad arguments, 3 = timed out,
/// 4 = stopped at a confirmation (declined), 5 = stopped by the user.
@MainActor
enum TaskRunner {
    static let timeoutSeconds = 120
    static let exitDeclined: Int32 = 4
    static let exitStoppedByUser: Int32 = 5

    static func run(arguments: [String], settings: AppSettings, perception: PerceptionEngine,
                    executor: ActionExecuting, permissions: PermissionsProviding) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let options = DebugOptions(arguments: arguments)
        if let problem = options.problem {
            print(problem)
            return 2
        }
        guard let instruction = DebugOptions.value(after: "--run-task", in: arguments)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !instruction.isEmpty else {
            print("usage: Freefall --run-task \"<instruction>\" [--model <id>] [--base-url <url>]")
            return 2
        }
        let modelID = options.modelID ?? settings.model
        var agentSettings = settings.agentSettings
        agentSettings.model = modelID
        agentSettings.instantCommands = false // this mode tests the model
        let frozen = agentSettings

        let session: ClaudeSessioning
        let api = DebugOptions.apiConfig(for: modelID, baseURL: options.baseURL, settings: settings)
        if let problem = api.problem {
            print("error: \(problem)")
            return 2
        }
        if let config = api.config {
            session = makeAPISession(config, sharedServerFile: false)
            print("model: \(config.model) on \(config.providerName) (\(config.baseURL.absoluteString)), screenshots \(config.sendsImages ? "on" : "off")")
        } else {
            _ = await ClaudeCLI.status(override: settings.claudePath) // finds the CLI off the main thread
            guard ClaudeCLI.makeLaunchConfig(settings: frozen) != nil else {
                print("error: Claude Code CLI not found. Install Claude Code, then run claude in Terminal once to sign in.")
                return 2
            }
            session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: frozen) }, prewarmStandby: false)
            print("model: \(modelID) via Claude Code")
        }
        defer { session.shutdown() }

        for kind in [PermissionKind.accessibility, .screenRecording] where permissions.state(kind) != .granted {
            print("warning: \(kind.displayName) isn't granted to this process; actions or screenshots may fail.")
        }

        let ui = TaskRunnerUI()
        let proxy = PrintingExecutorProxy(inner: executor)
        let agent = AgentController(session: session, perception: perception, executor: proxy, ui: ui,
                                    settings: { frozen })

        // The kill switch: this run clicks and types into other apps, so Ctrl-C in the terminal may not
        // reach it. Stopping (not pausing) is the safe choice when nobody is watching the panel.
        let activity = UserActivityMonitor()
        var stoppedBy: String?
        func stopByUser(_ reason: String) {
            guard agent.phase.isBusy, stoppedBy == nil else { return }
            stoppedBy = reason
            agent.stop()
            print("          stopped by \(reason)")
        }
        activity.onDoubleEscape = { stopByUser("double Escape") }
        activity.onUserTakeover = { stopByUser("mouse or keyboard input") }
        defer { activity.stop() }

        var wasBusy = false
        agent.onPhaseChange = { phase in
            if phase.isBusy { wasBusy = true }
            activity.agentActive = phase.isBusy
            print("          [\(Self.describe(phase))]")
        }

        activity.start()
        print("To abort: press Escape twice, or move the mouse or type.")
        print("task: \(instruction)")
        let start = DispatchTime.now()
        proxy.start = start
        agent.submit(instruction, source: .typed)
        let deadline = start.uptimeNanoseconds + UInt64(timeoutSeconds) * 1_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if wasBusy, !agent.phase.isBusy { break }
            if !wasBusy, case .error = agent.phase { break }
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        if agent.phase.isBusy {
            agent.stop()
            print(String(format: "timed out after %.0f s; stopped the agent", seconds))
            return 3
        }
        if case let .error(message) = agent.phase {
            print(String(format: "error after %.1f s: ", seconds) + message)
            return 1
        }
        if let reason = stoppedBy {
            print(String(format: "stopped by %@ after %.1f s, %d actions", reason, seconds, proxy.performed))
            return exitStoppedByUser
        }
        if ui.declined > 0 {
            print(String(format: "stopped at a confirmation (declined) after %.1f s, %d actions", seconds, proxy.performed))
            return exitDeclined
        }
        print(String(format: "done in %.1f s, %d actions", seconds, proxy.performed))
        return 0
    }

    private static func describe(_ phase: AgentPhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .starting: return "starting"
        case .thinking: return "thinking"
        case .acting: return "acting"
        case .confirming: return "confirming"
        case .paused: return "paused"
        case .error: return "error"
        }
    }
}

/// Forwards to the real executor and prints each action as it is performed (and failures and `say`).
@MainActor
private final class PrintingExecutorProxy: ActionExecuting, ActionExecutorDelegate {
    private let inner: ActionExecuting
    weak var delegate: ActionExecutorDelegate?
    var start = DispatchTime.now()
    private(set) var performed = 0

    init(inner: ActionExecuting) {
        self.inner = inner
        inner.delegate = self
    }

    var isPaused: Bool {
        get { inner.isPaused }
        set { inner.isPaused = newValue }
    }

    func enqueue(_ action: Action) { inner.enqueue(action) }
    func drain() async { await inner.drain() }
    func cancelAll() { inner.cancelAll() }
    func takeFeedback() -> [String] { inner.takeFeedback() }

    private var elapsed: String {
        String(format: "%6d ms  ", (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    func executorWillPerform(_ action: Action, description: String) {
        performed += 1
        print(elapsed + action.shortDescription + (description == action.shortDescription ? "" : "  (\(description))"))
        delegate?.executorWillPerform(action, description: description)
    }

    func executorDidFail(_ action: Action, error: String) {
        print(elapsed + "FAILED \(action.shortDescription): \(error)")
        delegate?.executorDidFail(action, error: error)
    }

    func executorNeedsConfirmation(_ message: String) async -> Bool {
        await delegate?.executorNeedsConfirmation(message) ?? false
    }

    func executorDidSay(_ text: String) {
        delegate?.executorDidSay(text)
    }
}

/// Prints what the panel would show. Every confirmation is declined (and counted).
@MainActor
private final class TaskRunnerUI: AgentUI {
    private(set) var declined = 0

    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentActivity(_ text: String?) {}
    func agentSaid(_ text: String) { print("          say: \(text)") }
    func agentError(_ text: String) { print("          error: \(text)") }
    func agentConfirm(_ question: String) async -> Bool {
        declined += 1
        print("          confirm: \(question) → declined (--run-task declines every confirmation)")
        return false
    }
    func agentMetrics(_ metrics: TurnMetrics) {
        let parts = [("first token", metrics.firstTokenMs), ("first action", metrics.firstActionMs), ("turn", metrics.turnMs)]
            .compactMap { name, ms in ms.map { "\(name) \($0) ms" } }
        if !parts.isEmpty { print("          metrics: " + parts.joined(separator: ", ")) }
    }
    func agentTaskStarted(_ instruction: String) {}
}
