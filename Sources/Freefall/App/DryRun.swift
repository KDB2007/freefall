import AppKit
import FreefallCore

/// `Freefall --dry-run "task" [--model <id>] [--base-url <url>]`: reads the real screen (read-only), asks
/// the model, and prints the commands it would run without executing any of them. One model turn; nothing
/// is clicked or typed. Works with Claude Code models and any "<preset>/<model>" id (keys come from
/// FREEFALL_<PRESET>_API_KEY or the Keychain).
@MainActor
enum DryRun {
    static func run(task: String, options: DebugOptions, settings: AppSettings, perception: PerceptionEngine,
                    sink: @escaping (String) -> Void = { print($0) }) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        if let problem = options.problem {
            sink(problem)
            return 2
        }
        let modelID = options.modelID ?? settings.model
        var agentSettings = settings.agentSettings
        agentSettings.model = modelID
        let session: ClaudeSessioning
        let api = DebugOptions.apiConfig(for: modelID, baseURL: options.baseURL, settings: settings)
        if let problem = api.problem {
            sink("error: \(problem)")
            return 2
        }
        if let config = api.config {
            sink("model: \(config.model) on \(config.providerName) (\(config.baseURL.absoluteString)), screenshots \(config.sendsImages ? "on" : "off")\n")
            session = makeAPISession(config, sharedServerFile: false)
        } else {
            _ = await ClaudeCLI.status(override: settings.claudePath) // finds the CLI off the main thread
            let launch = agentSettings
            session = ClaudeSession(configProvider: { ClaudeCLI.makeLaunchConfig(settings: launch) },
                                    prewarmStandby: false)
        }
        defer { session.shutdown() }
        let executor = PrintingExecutor(sink: sink)
        let ui = PrintingUI(sink: sink)
        agentSettings.maxStepsPerTask = 0 // stop after the first reply
        agentSettings.instantCommands = false // these modes test the model
        let frozen = agentSettings
        let agent = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                    settings: { frozen })

        let observation = await perception.observe(includeScreenshot: false)
        sink(ObservationFormatter.format(observation))
        sink("\nUser: \(task)\n")

        let start = DispatchTime.now()
        executor.start = start
        agent.submit(task, source: .typed)
        // Wait for the loop to settle back to idle or error (max 60 s).
        for _ in 0..<600 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !agent.phase.isBusy { break }
        }
        if let m = agent.lastMetrics {
            sink("\nfirst token: \(m.firstTokenMs.map { "\($0) ms" } ?? "—")   first command: \(m.firstActionMs.map { "\($0) ms" } ?? "—")   turn: \(m.turnMs.map { "\($0) ms" } ?? "—")")
        }
        if case let .error(message) = agent.phase {
            sink("error: \(message)")
            return 1
        }
        return 0
    }
}

/// Prints actions instead of performing them.
@MainActor
private final class PrintingExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    var start = DispatchTime.now()
    private let sink: (String) -> Void

    init(sink: @escaping (String) -> Void) { self.sink = sink }

    func enqueue(_ action: Action) {
        let ms = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        sink(String(format: "%6d ms  ", ms) + action.shortDescription)
    }

    func drain() async {}
    func cancelAll() {}
    func takeFeedback() -> [String] { [] }
}

@MainActor
private final class PrintingUI: AgentUI {
    private let sink: (String) -> Void

    init(sink: @escaping (String) -> Void) { self.sink = sink }

    func agentPhaseChanged(_ phase: AgentPhase) {}
    func agentActivity(_ text: String?) {}
    func agentSaid(_ text: String) { sink("          say: \(text)") }
    func agentError(_ text: String) { sink("error: \(text)") }
    func agentConfirm(_ question: String) async -> Bool {
        sink("          confirm: \(question) → (dry run: declined)")
        return false
    }
    func agentMetrics(_ metrics: TurnMetrics) {}
    func agentTaskStarted(_ instruction: String) {}
}
