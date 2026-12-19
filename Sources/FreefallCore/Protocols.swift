import CoreGraphics
import Foundation

// MARK: - Shared value types

public enum AgentPhase: Equatable, Sendable {
    case idle
    /// Launching / connecting to the Claude CLI.
    case starting
    /// Waiting for the model's first tokens.
    case thinking
    /// Running commands (the model may still be streaming).
    case acting
    /// Waiting for the user to approve a `confirm`.
    case confirming
    /// The user took over the mouse/keyboard; actions are paused.
    case paused
    case error(String)

    public var isBusy: Bool {
        switch self {
        case .starting, .thinking, .acting, .confirming, .paused: return true
        case .idle, .error: return false
        }
    }
}

public enum InputSource: Sendable, Equatable {
    case typed, voice
}

public enum ScreenshotPolicy: String, Sendable, CaseIterable, Equatable {
    /// Attach a screenshot on the first look at a task, when the element list is sparse,
    /// and whenever the model asks for one.
    case auto
    case always
    case never
}

/// Whether Freefall asks before risky steps in an app (Settings, per bundle id).
public enum ConfirmationPolicy: String, Sendable, Equatable {
    case ask, never
}

/// A snapshot of the settings the agent loop needs, read at the start of each turn.
public struct AgentSettings: Sendable, Equatable {
    public var model: String
    public var effort: String
    public var maxStepsPerTask: Int
    public var screenshotPolicy: ScreenshotPolicy
    public var customInstructions: String
    /// Path to the `claude` binary; empty = auto-detect.
    public var claudePath: String
    /// Pause after a batch of UI commands before the first look, so the UI can update. If that look still
    /// shows the screen the batch acted on, the loop looks again for a short while (see `SettleTracker`).
    public var settleDelayMs: Int
    /// In `.auto` screenshot mode, attach a screenshot when fewer elements than this were found.
    public var sparseElementThreshold: Int
    /// Run simple requests ("open Safari", "new tab") without a model turn (see `InstantCommands`).
    public var instantCommands: Bool
    /// Per-app confirmation policy by bundle id (missing = ask). Never suppresses the
    /// executor's hard gates or model-written confirms; only Freefall's own prompts.
    public var confirmationPolicy: [String: ConfirmationPolicy]
    /// The microphone stays open for follow-ups (a spoken conversation): a long thread gets a
    /// larger — still bounded — context budget before the session starts over.
    public var conversationMode: Bool
    /// Speech-to-text engine: "auto" (WhisperKit if local model loads, else Apple), "apple", "whisperkit".
    public var speechEngine: String

    public init(model: String = "haiku", effort: String = "low", maxStepsPerTask: Int = 40,
                screenshotPolicy: ScreenshotPolicy = .auto, customInstructions: String = "",
                claudePath: String = "", settleDelayMs: Int = 120, sparseElementThreshold: Int = 12,
                instantCommands: Bool = true, confirmationPolicy: [String: ConfirmationPolicy] = [:],
                conversationMode: Bool = false, speechEngine: String = "auto") {
        self.instantCommands = instantCommands
        self.confirmationPolicy = confirmationPolicy
        self.conversationMode = conversationMode
        self.speechEngine = speechEngine
        self.model = model
        self.effort = effort
        self.maxStepsPerTask = maxStepsPerTask
        self.screenshotPolicy = screenshotPolicy
        self.customInstructions = customInstructions
        self.claudePath = claudePath
        self.settleDelayMs = settleDelayMs
        self.sparseElementThreshold = sparseElementThreshold
    }
}

/// What we know about the local Claude Code CLI.
public struct ClaudeStatus: Sendable, Equatable {
    public var cliPath: String?
    public var version: String?
    public var loggedIn: Bool
    /// e.g. "claude.ai", "api_key", "none".
    public var authMethod: String?
    /// Human-readable detail or error.
    public var detail: String?

    public init(cliPath: String? = nil, version: String? = nil, loggedIn: Bool = false,
                authMethod: String? = nil, detail: String? = nil) {
        self.cliPath = cliPath
        self.version = version
        self.loggedIn = loggedIn
        self.authMethod = authMethod
        self.detail = detail
    }

    public var isInstalled: Bool { cliPath != nil }
}

/// Latency numbers for the most recent model turn.
public struct TurnMetrics: Sendable, Equatable {
    /// Message sent → first streamed token.
    public var firstTokenMs: Int?
    /// Message sent → first command started executing.
    public var firstActionMs: Int?
    /// Message sent → turn result.
    public var turnMs: Int?
    /// Time spent building the observation that started this turn.
    public var perceptionMs: Int?
    /// Time spent looking again after the first look, until the screen showed the previous batch's effect
    /// (or the wait ran out). nil when the first look was used.
    public var settleMs: Int?

    public init(firstTokenMs: Int? = nil, firstActionMs: Int? = nil, turnMs: Int? = nil, perceptionMs: Int? = nil,
                settleMs: Int? = nil) {
        self.firstTokenMs = firstTokenMs
        self.firstActionMs = firstActionMs
        self.turnMs = turnMs
        self.perceptionMs = perceptionMs
        self.settleMs = settleMs
    }
}

// MARK: - Component protocols (implemented in the app target, mocked in tests)

/// Builds `<screen>` observations.
@MainActor
public protocol Perceiving: AnyObject {
    /// Snapshot of the frontmost app. Should usually finish within ~250 ms.
    func observe(includeScreenshot: Bool) async -> ScreenObservation
    /// A snapshot that carries a screenshot only when `needsScreenshot` says the element list isn't
    /// enough (sparse, or no Accessibility), and Screen Recording is available. Implementations should
    /// decide right after reading the tree and capture in the same pass, for the display and canvas
    /// already worked out (any frame since the pass started will do), instead of observing twice.
    /// `needsScreenshot` is pure and may be called on any thread. The default implementation observes
    /// a second time with a screenshot.
    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation
}

extension Perceiving {
    @MainActor
    public func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        let first = await observe(includeScreenshot: false)
        guard first.screenshotJPEG == nil, first.screenRecordingAvailable, needsScreenshot(first) else { return first }
        return await observe(includeScreenshot: true)
    }
}

/// Runs actions in order, one at a time.
///
/// When a command that touches the UI fails, or the user declines a confirmation, the executor drops
/// the rest of the queue and every action enqueued after it until `takeFeedback` or `cancelAll`, and
/// reports what it skipped in the feedback (see `BatchDrop`). It still calls `executorDidFail`.
@MainActor
public protocol ActionExecuting: AnyObject {
    var delegate: ActionExecutorDelegate? { get set }
    /// While true, the queue waits (user took over the mouse/keyboard).
    var isPaused: Bool { get set }
    /// Queue an action behind those already queued. Returns immediately. Control actions
    /// (`look`, `done`) are ignored by the executor; the agent loop handles them.
    func enqueue(_ action: Action)
    /// Suspends until every queued action has finished (or the queue was cancelled).
    func drain() async
    /// Drops queued actions and abandons the one in flight as soon as possible.
    func cancelAll()
    /// Results and errors since the last call, for the next `<screen>`'s feedback section.
    func takeFeedback() -> [String]
    /// The pid of the app the batch's last `open` brought (or was bringing) to the front, until
    /// `takeFeedback` or `cancelAll`; nil when no `open` ran or it opened nothing with a pid.
    var openedAppPID: Int32? { get }
}

extension ActionExecuting {
    public var openedAppPID: Int32? { nil }
}

@MainActor
public protocol ActionExecutorDelegate: AnyObject {
    func executorWillPerform(_ action: Action, description: String)
    func executorDidFail(_ action: Action, error: String)
    /// For `confirm`: return true to continue. Returning false makes the executor cancel the rest of the queue.
    func executorNeedsConfirmation(_ message: String) async -> Bool
    /// For `say`.
    func executorDidSay(_ text: String)
}

/// The user-facing surface the agent loop reports to (the command panel).
@MainActor
public protocol AgentUI: AnyObject {
    func agentPhaseChanged(_ phase: AgentPhase)
    /// What is happening right now ("Click #12 “Send”"), nil to clear.
    func agentActivity(_ text: String?)
    /// A message for the user (`say`, prose, or a status note).
    func agentSaid(_ text: String)
    func agentError(_ text: String)
    func agentConfirm(_ question: String) async -> Bool
    func agentMetrics(_ metrics: TurnMetrics)
    /// A new task started (the panel may clear old messages).
    func agentTaskStarted(_ instruction: String)
    /// The task ended: true when the model wrote done, false on error, stop or decline.
    /// Default no-op for UIs that don't need it.
    func agentTaskFinished(successfully: Bool)
}

extension AgentUI {
    public func agentTaskFinished(successfully: Bool) {}
}

/// The model backend: a long-lived `claude -p --input-format stream-json` process.
@MainActor
public protocol ClaudeSessioning: AnyObject {
    /// Called on the main actor for every decoded stdout event.
    var eventHandler: ((ClaudeEvent) -> Void)? { get set }
    /// Called on the main actor when the process exits unexpectedly (message = last stderr lines).
    var terminationHandler: ((String?) -> Void)? { get set }
    var isRunning: Bool { get }
    /// Launch (or adopt a pre-warmed process) if not already running.
    func start() throws
    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws
    /// Interrupt the current turn (control request). A `result` event follows.
    func interrupt()
    /// Drop the conversation and continue with a fresh process (pre-warmed if possible).
    func restart(config: ClaudeLaunchConfig?) throws
    func shutdown()
}
