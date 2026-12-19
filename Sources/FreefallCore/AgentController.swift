import Foundation
import os

private let agentLog = Logger(subsystem: "app.freefall", category: "agent")

/// The agent loop: observe the screen → send it to Claude → run each streamed command the moment its
/// line arrives → observe again, until the model writes `done` (or answers, or the user stops it).
///
/// Everything runs on the main actor. Asynchronous steps (observing, draining the executor, waiting
/// for a confirmation, settling) are tagged with a task *generation*; `stop`, steering and errors bump
/// it, so work belonging to an older task can never act on a newer one.
@MainActor
public final class AgentController: ActionExecutorDelegate {

    /// Every change is reported to `ui.agentPhaseChanged` and `onPhaseChange`.
    public private(set) var phase: AgentPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            ui.agentPhaseChanged(phase)
            onPhaseChange?(phase)
        }
    }

    public var onPhaseChange: ((AgentPhase) -> Void)?
    public private(set) var lastMetrics: TurnMetrics?

    private let session: ClaudeSessioning
    private let perception: Perceiving
    private let executor: ActionExecuting
    private let ui: AgentUI
    private let settings: @MainActor () -> AgentSettings

    // MARK: Task state

    private var generation = 0
    private var stepCount = 0
    private var formatRetries = 0
    /// Progress tracking within a task: the screen the last commands acted on, those commands, and how many
    /// batches in a row repeated the previous one without changing the screen.
    private var lastScreenFingerprint: Int?
    private var lastBatch: [Action] = []
    private var pendingBatch: [Action] = []
    private var repeatStreak = 0
    /// The task's first message, until it has been sent (a steer before then folds into it).
    private var unsentTaskInstruction: String?
    private var pendingSteer: String?
    /// A steer is waiting for the interrupted turn's `result` before it is sent.
    private var steerAwaitsInterruptedResult = false
    private var steerTimeoutTask: Task<Void, Never>?
    private var phaseBeforeConfirm: AgentPhase?
    /// An off-main lookup for the CLI (login shell) is running.
    private var resolvingCLI = false
    /// The task's first message waits for that lookup.
    private var taskAwaitsCLI = false
    /// The screen the live turn's commands refer to (for the risk gate; no screenshot kept).
    private var screenForGate: ScreenObservation?
    /// The first command of the live turn that failed or was refused before it ran, and why. The rest of
    /// the batch is dropped (by the executor, see `BatchDrop`, or here for refused lines), and a `done`
    /// in that turn doesn't count. Reset when the next message goes out.
    private var batchFailure: (command: String, error: String)?
    /// Turns in a row that had a failure and made no progress (the same failure as the turn before, or a
    /// screen that didn't change); the task stops at `maxFailedTurns`.
    private var consecutiveFailedTurns = 0
    /// The failure of the last turn that had one, to tell a repeat from a new problem.
    private var lastFailure: (command: String, error: String)?
    /// The failure of the batch whose continuation is being prepared; judged once its screen is read.
    private var drainedFailure: (command: String, error: String)?
    /// The look (and settle) after a batch, a done check, or the first look of a task or steer. Cancelled
    /// whenever the task is abandoned, so its in-flight walk frees the perception queue for the next look.
    private var lookTask: Task<Void, Never>?
    /// How often a `done` was refused in this task (see `DoneCheck`); a second refusal ends the task.
    private var doneRefusals = 0
    /// The last instant scroll, so "again" can repeat it.
    private var lastInstantScroll: (at: Date, dy: Int)?

    // MARK: Observation prefetch
    //
    // While the user is still speaking, a speculative AX walk can start before the utterance is
    // committed. It is used only if the resulting task starts moments later, on the same app, for
    // the same generation, and with no screenshot expected — otherwise it is dropped and the task
    // observes as it always did. See `prefetchForSpeech()`.

    /// A screen observation captured speculatively during speech.
    struct PrefetchedObservation {
        var observation: ScreenObservation
        /// The frontmost app when the capture started (compared again when it is consumed).
        var bundleID: String?
        var capturedAt: Date
        /// The task generation the capture belongs to: a stop, steer or takeover changes it.
        var generation: Int
    }

    /// Why a prefetched observation was not used for a task.
    enum PrefetchMissReason: String, Equatable {
        case busy
        case stale
        case appChanged = "app changed"
        case generationChanged = "generation changed"
        case screenshotNeeded = "screenshot needed"
    }

    enum PrefetchOutcome: Equatable {
        case hit(age: TimeInterval)
        case miss(PrefetchMissReason)
    }

    /// How long a prefetched observation stays usable (measured from the end of the capture).
    var prefetchMaxAge: TimeInterval = 2.5
    /// The most recent completed prefetch, until it is consumed or discarded.
    var prefetchedObservation: PrefetchedObservation?
    /// The in-flight prefetch (one at a time).
    var prefetchTask: Task<Void, Never>?
    /// Identifies the current prefetch so an abandoned capture can never publish its result.
    private var prefetchSequence = 0
    /// Receives one line per prefetched observation considered at task start, for the activity log.
    public var onPrefetchLog: ((String) -> Void)?
    /// Receives one summary line per task with the timings for tuning, for the activity log.
    public var onTurnLog: ((String) -> Void)?

    /// Timings for the current task, from submission to finish.
    private struct TaskTiming {
        let submittedAt: ContinuousClock.Instant
        /// Submit → first observation ready (sent to the model).
        var perceiveMs: Int?
        /// Observation sent → first model output of the task.
        var modelMs: Int?
        /// Submit → first action started executing.
        var firstActionAt: ContinuousClock.Instant?
    }
    private var taskTiming: TaskTiming?

    // MARK: CLI turn bookkeeping
    //
    // The CLI handles messages strictly in order, so stream events always belong to the oldest turn
    // that has no `result` yet. Interrupted turns stay counted until their result arrives; while the
    // oldest outstanding turn is an ignored one, every stream event is dropped.

    private var outstandingTurns = 0
    private var ignoredTurns = 0
    /// A turn whose output we act on is running.
    private var turnInFlight: Bool { outstandingTurns > ignoredTurns }
    /// Stream events currently belong to the live turn.
    private var acceptingStream: Bool { outstandingTurns > 0 && ignoredTurns == 0 }

    private var parser = StreamingActionParser()
    private var turn = TurnState()

    // MARK: Conversation state

    private var conversationTurns = 0
    /// Size of the conversation after the latest turn, from the CLI's usage report (0 if unknown).
    private var contextTokens = 0
    /// The last task stopped at the step limit, so the next one is probably "keep going".
    /// Readable by the app layer as routing evidence; reset when the next task launches.
    public private(set) var lastTaskHitStepLimit = false
    private var lastActivity: Date?
    /// Launch-relevant settings changed while busy; restart before the next task.
    private var needsRestart = false
    /// The settings the current CLI process was launched with (nil if unknown).
    private var launchSettings: AgentSettings?

    static let staleConversationInterval: TimeInterval = 15 * 60
    /// Every turn re-reads the whole conversation (a full <screen> per turn), so a long one slows
    /// down the first token. A new task starts a fresh conversation past these limits.
    static let maxConversationTurns = 20
    static let maxConversationTokens = 50_000
    /// Conversation mode keeps the microphone open for follow-ups, so a spoken thread gets a larger
    /// (still bounded) history before it is cut off mid-conversation.
    static let conversationModeMaxTurns = 40
    static let conversationModeMaxTokens = 90_000
    /// Even "keep going" after the step limit starts afresh past this, well before the context
    /// window fills up and the CLI has to compact it. Absolute ceiling in every mode.
    static let hardConversationTokens = 150_000
    /// How long a steer waits for the interrupted turn's `result` before it is sent anyway.
    var steerResultTimeout: Duration = .milliseconds(1500)
    /// How long a `done` check waits for the screen to show the last command's effect, and how often it looks.
    /// Both count from the end of the batch, first look (`settleDelayMs`) included: the check is the settle.
    var doneCheckTimeout: Duration = .milliseconds(1500)
    var doneCheckInterval: Duration = .milliseconds(150)
    /// When the first look after a batch still shows the screen the batch acted on, look again after these
    /// waits (the last repeats) until it changes, then until two looks match, within the cap (see `SettleTracker`).
    var settleRechecks: [Duration] = [.milliseconds(150), .milliseconds(250), .milliseconds(500)]
    var settleQuiet: Duration = .milliseconds(100)
    var settleCap: Duration = .milliseconds(1000)
    /// An app being opened or brought to the front can take longer.
    var settleCapAfterOpen: Duration = .milliseconds(1500)
    static let maxFailedTurns = 3
    /// The bundle id of the app that would get an instant command's keys: nil when unknown or when
    /// Freefall itself is in front, so app-specific shortcuts go to the model. The app sets it.
    public var frontmostBundleID: @MainActor () -> String? = { nil }
    /// Whether Freefall itself is the frontmost app (after Settings, say): instant key shortcuts would land
    /// in its own windows, so those requests go to the model. The app sets it.
    public var frontmostIsSelf: @MainActor () -> Bool = { false }
    /// Resolves an `open` target (an app name) to its bundle id, for the per-app confirmation
    /// policy. The app sets it; tests replace it. nil means the opened app is unknown, so the
    /// screen app's policy is not applied.
    public var bundleIDForOpenTarget: @MainActor (String) -> String? = { _ in nil }
    /// Whether secure keyboard entry is on (password fields, login windows). The prefetch backs off
    /// while the user may be typing a secret. The app sets it; tests replace it.
    public var secureInputEnabled: @MainActor () -> Bool = { false }
    /// Finds the CLI off the main thread, login shell included, so the session's next launch finds
    /// it in the cache (`ClaudeCLI.makeLaunchConfig` never asks a login shell on the main thread).
    /// Returns whether it was found. Tests replace it.
    var locateCLI: @MainActor (AgentSettings) async -> Bool = { await ClaudeCLI.resolve(override: $0.claudePath) != nil }

    static let takeoverFeedback = "The user took over the mouse and keyboard: your commands that hadn't run yet were dropped, "
        + "and the screen may have changed. Check it before you continue."

    public init(session: ClaudeSessioning, perception: Perceiving, executor: ActionExecuting, ui: AgentUI,
                settings: @escaping @MainActor () -> AgentSettings) {
        self.session = session
        self.perception = perception
        self.executor = executor
        self.ui = ui
        self.settings = settings
        executor.delegate = self
        session.eventHandler = { [weak self] event in self?.handle(event) }
        session.terminationHandler = { [weak self] stderrTail in self?.sessionTerminated(stderrTail) }
    }

    // MARK: Public API

    /// Speculatively observes the screen while the user is still speaking, so a voice task that
    /// starts moments later can reuse the observation instead of paying for the AX walk after the
    /// utterance is committed. No-op while busy, while secure input is on, when the microphone
    /// isn't listening (the caller only invokes this from speech partials), or when a capture is
    /// already in flight or a fresh one is held. AX tree only: never a screenshot.
    public func prefetchForSpeech() {
        guard !phase.isBusy, !secureInputEnabled() else { return }
        guard prefetchTask == nil else { return }
        let now = Date()
        let bundle = frontmostBundleID()
        if let existing = prefetchedObservation, existing.generation == generation,
           now.timeIntervalSince(existing.capturedAt) < prefetchMaxAge, existing.bundleID == bundle {
            return // Already have a fresh observation of this app.
        }
        discardPrefetch()
        let seq = prefetchSequence
        let gen = generation
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            var observation = await self.perception.observe(includeScreenshot: false)
            guard seq == self.prefetchSequence else { return }
            self.prefetchTask = nil
            guard !Task.isCancelled, gen == self.generation, !self.phase.isBusy else { return }
            observation.screenshotJPEG = nil // AX walk only: never carry pixels the task wouldn't have asked for.
            self.prefetchedObservation = PrefetchedObservation(observation: observation, bundleID: bundle,
                                                                capturedAt: Date(), generation: gen)
        }
    }

    /// Drops any in-flight or completed prefetch (a stop, steer, takeover, task end or task start).
    private func discardPrefetch() {
        prefetchSequence += 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedObservation = nil
    }

    /// Whether a prefetched observation may be used for a task starting now. Pure, for testing.
    static func prefetchOutcome(for prefetched: PrefetchedObservation, now: Date, maxAge: TimeInterval,
                                isBusy: Bool, generation: Int, frontmostBundleID: String?,
                                settings: AgentSettings) -> PrefetchOutcome {
        if isBusy { return .miss(.busy) }
        if prefetched.generation != generation { return .miss(.generationChanged) }
        let age = max(0, now.timeIntervalSince(prefetched.capturedAt))
        if age > maxAge { return .miss(.stale) }
        if prefetched.bundleID != frontmostBundleID { return .miss(.appChanged) }
        // The prefetch never captures a screenshot. Reuse it only when the normal first look
        // wouldn't have carried one either, so the model sees exactly what it otherwise would.
        if needsScreenshot(policy: settings.screenshotPolicy, modelAsked: false,
                           observation: prefetched.observation, sparseThreshold: settings.sparseElementThreshold) {
            return .miss(.screenshotNeeded)
        }
        return .hit(age: age)
    }

    /// Consumes the prefetched observation if it is still valid for a task starting now, logging
    /// the outcome. nil means the task observes the screen the usual way.
    private func consumePrefetchedObservation(for current: AgentSettings) -> ScreenObservation? {
        if prefetchTask != nil {
            // A capture still running: never wait for it (that could make the task slower).
            discardPrefetch()
            onPrefetchLog?("prefetch: miss (in flight)")
            return nil
        }
        guard let prefetched = prefetchedObservation else { return nil }
        prefetchedObservation = nil
        let now = Date()
        let outcome = Self.prefetchOutcome(for: prefetched, now: now, maxAge: prefetchMaxAge,
                                           isBusy: phase.isBusy, generation: generation,
                                           frontmostBundleID: frontmostBundleID(), settings: current)
        switch outcome {
        case let .hit(age):
            onPrefetchLog?(String(format: "prefetch: hit (captured %.1fs ago)", age))
            var observation = prefetched.observation
            observation.screenshotJPEG = nil
            return observation
        case let .miss(reason):
            onPrefetchLog?("prefetch: miss (\(reason.rawValue))")
            return nil
        }
    }

    /// Spawns the CLI ahead of the first task (costs no tokens).
    public func prewarm() {
        guard !session.isRunning else { return }
        do {
            try startPrewarmed()
        } catch ClaudeSessionError.cliNotFound {
            // Not at a usual install location. A login shell may know it, but never on the main thread.
            resolveCLIInBackground()
        } catch {
            agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startPrewarmed() throws {
        try session.start()
        resetConversation()
        launchSettings = settings()
        needsRestart = false
    }

    /// A new task when idle; otherwise steers the running task toward the new instruction.
    public func submit(_ instruction: String, source: InputSource) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if phase.isBusy {
            steer(text)
        } else {
            startTask(text)
        }
    }

    public func stop() {
        generation += 1
        cancelLook()
        discardPrefetch()
        executor.cancelAll()
        // Results and skip notes of the stopped batch must not reach the next task's first screen.
        _ = executor.takeFeedback()
        executor.isPaused = false
        batchFailure = nil
        clearSteer()
        unsentTaskInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
        }
        phase = .idle
        ui.agentActivity(nil)
        ui.agentTaskFinished(successfully: false)
        logTurnTiming()
    }

    /// Stops and continues with a fresh CLI process (pre-warmed when possible).
    public func newConversation() {
        stop()
        do {
            try session.restart(config: nil)
            launchSettings = settings()
        } catch {
            // Never keep the old conversation alive by accident; the next task launches anew.
            session.shutdown()
            launchSettings = nil
            agentLog.info("Restart failed: \(error.localizedDescription, privacy: .public)")
        }
        resetConversation()
        needsRestart = false
    }

    /// The user grabbed the mouse/keyboard. Everything queued or still streaming was planned for the
    /// screen as it was, so (as with a steer) it is dropped, the live turn is interrupted, and the task
    /// carries on from a fresh look at the screen in `userResumed()`.
    /// Ignored while confirming (the user is answering the prompt) or when not busy.
    public func userTookOver() {
        guard phase.isBusy, phase != .paused, phase != .confirming else { return }
        generation += 1
        cancelLook()
        discardPrefetch()
        executor.cancelAll()
        executor.isPaused = true
        batchFailure = nil
        drainedFailure = nil
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
        }
        // A steer waiting for its interrupted turn goes out on resume instead, with a fresh look.
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        phase = .paused
    }

    /// The user let go: look at the screen again and continue from there.
    public func userResumed() {
        guard phase == .paused else { return }
        executor.isPaused = false
        guard !taskAwaitsCLI else {
            phase = .starting // The first message goes out once the CLI is found.
            return
        }
        let gen = generation
        let outgoing: Outgoing
        if unsentTaskInstruction != nil {
            outgoing = .task
        } else if pendingSteer != nil {
            outgoing = .steer
        } else {
            outgoing = .continuation(extraFeedback: [Self.takeoverFeedback])
        }
        phase = session.isRunning ? .thinking : .starting
        lookTask = Task { [weak self] in await self?.observeAndSend(outgoing, wantScreenshot: false, generation: gen) }
    }

    /// Applies new settings: restarts the CLI right away when idle, or before the next task when busy.
    /// Settings that don't affect the CLI process (steps, screenshots…) take effect on the next turn
    /// without dropping the conversation.
    public func settingsChanged() {
        let current = settings()
        if let launched = launchSettings, Self.sameLaunchSettings(launched, current) {
            needsRestart = false
            return
        }
        if phase.isBusy {
            needsRestart = true
            return
        }
        needsRestart = false
        guard session.isRunning else { return } // The next start() reads the new configuration.
        do {
            try session.restart(config: nil)
            launchSettings = current
        } catch {
            session.shutdown()
            launchSettings = nil
            agentLog.info("Restart after settings change failed: \(error.localizedDescription, privacy: .public)")
        }
        resetConversation()
    }

    // MARK: ActionExecutorDelegate

    public func executorWillPerform(_ action: Action, description: String) {
        if var timing = taskTiming, timing.firstActionAt == nil {
            timing.firstActionAt = ContinuousClock.now
            taskTiming = timing
        }
        ui.agentActivity(description)
    }

    public func executorDidFail(_ action: Action, error: String) {
        instantRunFailed = true
        // The executor drops the rest of the batch; the model hears about it through
        // `executor.takeFeedback()` in the next <screen>, and this turn's `done` doesn't count.
        if BatchDrop.failureDropsRest(action), batchFailure == nil {
            batchFailure = (action.shortDescription, error)
        }
        let what = action.shortDescription
        ui.agentActivity("Couldn't \(what.prefix(1).lowercased() + what.dropFirst()): \(error)")
    }

    public func executorNeedsConfirmation(_ message: String) async -> Bool {
        let gen = generation
        if phase != .confirming { phaseBeforeConfirm = phase }
        phase = .confirming
        let approved = await ui.agentConfirm(message)
        guard gen == generation else { return false }
        let restored = phaseBeforeConfirm ?? .acting
        phaseBeforeConfirm = nil
        guard approved else {
            // Ends the task now, even if the model is still streaming more commands.
            stop()
            ui.agentSaid("Okay, I stopped there.")
            return false
        }
        phase = restored
        return true
    }

    public func executorDidSay(_ text: String) {
        ui.agentSaid(text)
    }

    // MARK: Starting and steering

    /// Set when an action fails during an instant command, so the task falls back to the model.
    private var instantRunFailed = false

    /// Runs a request the instant-command grammar understood, without a model turn. If any command fails
    /// (an app name that isn't installed, say), the request goes to the model with that feedback.
    /// Per-app confirmation policy (Settings): the app being acted on is trusted, so Freefall's
    /// own RiskGate prompts are skipped there. Model-written confirms and the executor's
    /// hard gates (passwords, destructive shortcuts) are never suppressed.
    /// `openedApp` is the target of an `open` earlier in the same batch: later commands go to
    /// that app, not the app on `screenForGate`, so its policy applies instead.
    private func confirmationSuppressed(openedApp: String? = nil) -> Bool {
        let bundle: String?
        if let openedApp {
            if let target = bundleIDForOpenTarget(openedApp) {
                bundle = target
            } else if Self.normalizedAppName(openedApp) == Self.normalizedAppName(screenForGate?.appName ?? "") {
                bundle = screenForGate?.bundleID ?? frontmostBundleID()
            } else {
                // An app we can't identify: never lend the previous app's trust to it.
                return false
            }
        } else {
            bundle = screenForGate?.bundleID ?? frontmostBundleID()
        }
        guard let bundle else { return false }
        return settings().confirmationPolicy[bundle] == .never
    }

    private static func normalizedAppName(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasSuffix(".app") { n.removeLast(4) }
        return n
    }

    private func runInstant(_ actions: [Action], instruction: String) {
        generation += 1
        cancelLook()
        discardPrefetch()
        let gen = generation
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        executor.isPaused = false
        instantRunFailed = false
        // Ends any dropping left from a task that ended on a failure, so these commands run.
        _ = executor.takeFeedback()
        ui.agentTaskStarted(instruction)
        phase = .acting
        for action in actions {
            if let question = RiskGate.question(for: action, screen: screenForGate, openedApp: nil),
               !confirmationSuppressed() {
                executor.enqueue(.confirm(question))
            }
            executor.enqueue(action)
        }
        // "again" repeats a scroll, and nothing else.
        let scrollLines: Int? = actions.allSatisfy({ if case .scroll = $0 { return true } else { return false } })
            ? actions.last.flatMap { if case let .scroll(_, _, dy) = $0 { return dy } else { return nil } } : nil
        Task { [weak self, executor] in
            await executor.drain()
            guard let self, gen == self.generation else { return }
            if self.instantRunFailed {
                agentLog.info("Instant command failed; asking the model")
                // The failure (and anything it made the executor skip) reaches the model as feedback.
                self.startTask(instruction, allowInstant: false)
            } else {
                _ = executor.takeFeedback()
                self.lastInstantScroll = scrollLines.map { (Date(), $0) }
                self.finishTask()
            }
        }
    }

    private func startTask(_ instruction: String, allowInstant: Bool = true) {
        if taskTiming == nil {
            taskTiming = TaskTiming(submittedAt: ContinuousClock.now)
        }
        let current = settings()
        if allowInstant, current.instantCommands,
           let actions = InstantCommands.actions(for: instruction, frontmostBundleID: frontmostBundleID(),
                                                 frontIsSelf: frontmostIsSelf(), lastScroll: lastInstantScroll) {
            runInstant(actions, instruction: instruction)
            return
        }
        lastInstantScroll = nil // "again" after a model task is not about the old scroll.
        // Reuse the observation taken while the user was still speaking, if it is still valid for
        // this task; otherwise observe after the task starts exactly as before.
        let prefetched = consumePrefetchedObservation(for: current)
        generation += 1
        cancelLook()
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        taskAwaitsCLI = false
        executor.isPaused = false
        unsentTaskInstruction = instruction
        ui.agentTaskStarted(instruction)

        phase = session.isRunning ? .thinking : .starting
        do {
            try launchForTask(current)
        } catch ClaudeSessionError.cliNotFound {
            // Not at any of the usual install locations. A login shell may know where it is, but that
            // lookup never runs on the main thread: the first message goes out once it's done.
            taskAwaitsCLI = true
            resolveCLIInBackground()
            return
        } catch {
            fail(with: error)
            return
        }
        if turnInFlight {
            // Not expected (a live turn means we were busy), but never mix two turns' output.
            ignoredTurns = outstandingTurns
            session.interrupt()
        }
        lookTask = Task { [weak self] in
            await self?.observeAndSend(.task, wantScreenshot: false, generation: gen, firstObservation: prefetched)
        }
    }

    /// Launches the CLI for a new task, or restarts it for a fresh conversation when the current one
    /// is stale, too long, or runs with other launch settings than `current` (e.g. a model picked just
    /// before submitting, before the debounced `settingsChanged()` arrived).
    private func launchForTask(_ current: AgentSettings) throws {
        let wasRunning = session.isRunning
        let stale = lastActivity.map { Date().timeIntervalSince($0) > Self.staleConversationInterval } ?? false
        let launchedDifferently = launchSettings.map { !Self.sameLaunchSettings($0, current) } ?? false
        if wasRunning && (needsRestart || stale || launchedDifferently || conversationIsTooLong(current)) {
            try session.restart(config: nil)
            resetConversation()
        } else {
            if !wasRunning { resetConversation() }
            try session.start()
        }
        needsRestart = false
        launchSettings = current
        lastTaskHitStepLimit = false
    }

    /// Checked between tasks, where switching to a fresh (pre-warmed) process costs nothing.
    /// Conversation mode gets a larger budget for follow-ups so a spoken thread isn't cut off.
    private func conversationIsTooLong(_ current: AgentSettings) -> Bool {
        if lastTaskHitStepLimit {
            // "keep going" needs the history: start over only before the context would overflow.
            return contextTokens > Self.hardConversationTokens
        }
        let maxTurns = current.conversationMode ? Self.conversationModeMaxTurns : Self.maxConversationTurns
        let maxTokens = current.conversationMode ? Self.conversationModeMaxTokens : Self.maxConversationTokens
        return conversationTurns > maxTurns || contextTokens > maxTokens
    }

    /// Looks for the CLI off the main thread (the login-shell lookup can take seconds), then launches
    /// it for the waiting task, or as a prewarm.
    private func resolveCLIInBackground() {
        guard !resolvingCLI else { return }
        resolvingCLI = true
        let current = settings()
        Task { [weak self] in
            guard let self else { return }
            let found = await self.locateCLI(current)
            self.resolvingCLI = false
            self.cliResolved(found: found)
        }
    }

    private func cliResolved(found: Bool) {
        guard taskAwaitsCLI else {
            // A prewarm: launch now unless something else already did.
            guard found, !phase.isBusy, !session.isRunning else { return }
            do {
                try startPrewarmed()
            } catch {
                agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        taskAwaitsCLI = false
        guard phase.isBusy, unsentTaskInstruction != nil else { return }
        do {
            guard found else { throw ClaudeSessionError.cliNotFound }
            try launchForTask(settings())
        } catch {
            fail(with: error)
            return
        }
        guard phase != .paused else { return } // userResumed() sends it.
        let gen = generation
        lookTask = Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
    }

    private func resetProgressTracking() {
        lastScreenFingerprint = nil
        lastBatch = []
        pendingBatch = []
        repeatStreak = 0
        batchFailure = nil
        consecutiveFailedTurns = 0
        lastFailure = nil
        drainedFailure = nil
        doneRefusals = 0
    }

    /// Feedback about progress for the next message, and whether to stop: compares the new screen with the
    /// one the last commands acted on. Only for screens with an element list (a screenshot-only screen
    /// can change without its elements changing).
    func progressNotes(for observation: ScreenObservation, afterBatch batch: [Action]) -> (notes: [String], stop: Bool) {
        let fingerprint = ScreenFingerprint.of(observation)
        defer {
            lastScreenFingerprint = fingerprint
            if !batch.isEmpty { lastBatch = batch }
        }
        guard let fingerprint, let previous = lastScreenFingerprint, !batch.isEmpty, fingerprint == previous else {
            repeatStreak = 0
            return ([], false)
        }
        repeatStreak = batch == lastBatch ? repeatStreak + 1 : 0
        if repeatStreak >= 2 { return ([], true) }
        var notes = ["the screen looks the same as before your last commands: they may not have worked"]
        if repeatStreak == 1 {
            notes.append("you repeated the same commands and nothing changed: don't repeat them; try another way or say what is blocking you")
        }
        return (notes, false)
    }

    /// Counts a failed turn toward `maxFailedTurns` when it made no progress: it failed the same way as the
    /// turn before, or the screen (`observation`, read after it) still matches the one it acted on. A turn
    /// that failed differently and changed the screen resets the count. Returns whether the task should stop.
    private func failedTurnsExhausted(_ failure: (command: String, error: String), observation: ScreenObservation) -> Bool {
        drainedFailure = nil
        let repeated = lastFailure.map { $0.command == failure.command && $0.error == failure.error } ?? false
        // Screens without a fingerprint can't be compared: count them, as a repeat.
        let unchanged = ScreenFingerprint.of(observation).map { $0 == lastScreenFingerprint } ?? true
        lastFailure = failure
        consecutiveFailedTurns = repeated || unchanged ? consecutiveFailedTurns + 1 : 0
        return consecutiveFailedTurns >= Self.maxFailedTurns
    }

    private func steer(_ instruction: String) {
        cancelLook()
        discardPrefetch()
        executor.cancelAll()
        if phase == .paused { executor.isPaused = false }
        phaseBeforeConfirm = nil
        generation += 1
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()

        if let unsent = unsentTaskInstruction {
            // The task's first message hasn't gone out yet (still observing): fold the new words into it.
            unsentTaskInstruction = "\(unsent); \(instruction)"
            if taskAwaitsCLI {
                phase = .starting // It goes out once the CLI is found.
            } else {
                phase = .thinking
                lookTask = Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
            }
            return
        }
        phase = .thinking

        pendingSteer = pendingSteer.map { "\($0); \(instruction)" } ?? instruction
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
            steerAwaitsInterruptedResult = true
            scheduleSteerTimeout()
        } else if !steerAwaitsInterruptedResult {
            lookTask = Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
        }
        // Otherwise the combined steer goes out when the interrupted turn's result arrives.
    }

    /// Safety net in case the interrupted turn's `result` never shows up.
    private func scheduleSteerTimeout() {
        guard steerTimeoutTask == nil else { return }
        let timeout = steerResultTimeout
        steerTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.steerTimeoutTask = nil
            if self.steerAwaitsInterruptedResult {
                agentLog.info("No result after interrupt; sending the new instruction anyway")
                self.sendPendingSteer()
            }
        }
    }

    private func sendPendingSteer() {
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        guard pendingSteer != nil else { return }
        let gen = generation
        lookTask = Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
    }

    private func cancelLook() {
        lookTask?.cancel()
        lookTask = nil
    }

    private func clearSteer() {
        pendingSteer = nil
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
    }

    // MARK: Observing and sending

    private enum Outgoing {
        case task
        case steer
        case continuation(extraFeedback: [String])
        case formatReminder(problems: [String])
    }

    /// Observes and sends `outgoing`. With `settle`, a continuation looks again while the screen still
    /// matches the one its batch acted on (see `SettleTracker`), so a slow app isn't reported as unchanged.
    private func observeAndSend(_ outgoing: Outgoing, wantScreenshot: Bool, generation gen: Int,
                                settle: (plan: SettleTracker.Plan, batchEnded: ContinuousClock.Instant)? = nil,
                                firstObservation: ScreenObservation? = nil) async {
        let current = settings()
        let clock = ContinuousClock()
        let started = clock.now
        let observed: ScreenObservation?
        if let firstObservation {
            observed = firstObservation
        } else {
            observed = await observeOnce(current, modelAsked: wantScreenshot, generation: gen)
        }
        guard var observation = observed, gen == generation else { return }
        var readStarted = started
        var settleMs: Int?
        if let settle, case .continuation = outgoing, !pendingBatch.isEmpty {
            // Each look again decides on the screenshot in its own pass (after the walk, one encode), so the
            // look that ends the settle already carries one under the same policy and isn't read again.
            let policy = current.screenshotPolicy
            let threshold = current.sparseElementThreshold
            let modelAsked = wantScreenshot
            let screenshotIf: @Sendable (ScreenObservation) -> Bool = { candidate in
                AgentController.needsScreenshot(policy: policy, modelAsked: modelAsked, observation: candidate,
                                                sparseThreshold: threshold)
            }
            guard let settled = await self.settle(settle.plan, baseline: lastScreenFingerprint, batchEnded: settle.batchEnded,
                                                  first: (observation, started), generation: gen,
                                                  screenshotIf: screenshotIf) else { return }
            if settled.reads > 1 {
                observation = settled.observation
                readStarted = settled.lastReadStarted
                settleMs = Self.milliseconds(started.duration(to: readStarted))
            }
        }
        let perceptionMs = Self.milliseconds(readStarted.duration(to: clock.now))
        send(outgoing, observation: observation, perceptionMs: perceptionMs, settleMs: settleMs)
    }

    /// One observation under the screenshot policy. nil when a stop or steer abandoned the task meanwhile.
    private func observeOnce(_ current: AgentSettings, modelAsked: Bool, generation gen: Int) async -> ScreenObservation? {
        let upFront = Self.screenshotUpFront(policy: current.screenshotPolicy, modelAsked: modelAsked)
        var observation: ScreenObservation
        if upFront || current.screenshotPolicy == .never {
            observation = await perception.observe(includeScreenshot: upFront)
        } else {
            // `.auto`: only pay for a screenshot once the element list turns out not to be enough. The
            // perception layer decides that in the same pass, right after reading the tree.
            let policy = current.screenshotPolicy
            let threshold = current.sparseElementThreshold
            observation = await perception.observe(screenshotIf: { candidate in
                AgentController.needsScreenshot(policy: policy, modelAsked: false, observation: candidate,
                                                sparseThreshold: threshold)
            })
        }
        guard gen == generation else { return nil }
        if current.screenshotPolicy == .never { observation.screenshotJPEG = nil }
        return observation
    }

    private struct Settled {
        var observation: ScreenObservation
        var reads: Int
        var lastReadStarted: ContinuousClock.Instant
    }

    /// Looks at the screen on `plan`'s schedule until it shows the batch's effect (or `goal` is met) or the
    /// plan runs out; the continuation and the done check share it. Looks after `first` carry a screenshot
    /// only when `screenshotIf` asks for one. nil when a stop or steer abandoned the task meanwhile.
    private func settle(_ plan: SettleTracker.Plan, baseline: Int?, batchEnded: ContinuousClock.Instant,
                        first: (observation: ScreenObservation, started: ContinuousClock.Instant)?, generation gen: Int,
                        goal: ((ScreenObservation) -> Bool)? = nil,
                        screenshotIf: (@Sendable (ScreenObservation) -> Bool)? = nil) async -> Settled? {
        let clock = ContinuousClock()
        var tracker = SettleTracker(baseline: baseline, plan: plan)
        var observation: ScreenObservation
        var started: ContinuousClock.Instant
        if let first {
            (observation, started) = first
        } else {
            started = clock.now
            observation = await perception.observe(includeScreenshot: false)
            guard gen == generation else { return nil }
        }
        while true {
            let step = tracker.record(fingerprint: ScreenFingerprint.of(observation), at: batchEnded.duration(to: clock.now),
                                      goalMet: goal?(observation))
            switch step {
            case .finish:
                return Settled(observation: observation, reads: tracker.reads, lastReadStarted: started)
            case let .wait(pause):
                try? await Task.sleep(for: pause)
                guard gen == generation else { return nil }
                started = clock.now
                if let screenshotIf {
                    observation = await perception.observe(screenshotIf: screenshotIf)
                } else {
                    observation = await perception.observe(includeScreenshot: false)
                }
                guard gen == generation else { return nil }
            }
        }
    }

    /// How a continuation settles after `batch` (see `SettleTracker`).
    private func continuationSettlePlan(after batch: [Action]) -> SettleTracker.Plan {
        let opensApp = batch.contains { if case .open = $0 { return true } else { return false } }
        return SettleTracker.Plan(recheckWaits: settleRechecks, quiet: settleQuiet,
                                  cap: opensApp ? settleCapAfterOpen : settleCap)
    }

    private func send(_ outgoing: Outgoing, observation: ScreenObservation, perceptionMs: Int, settleMs: Int? = nil) {
        let text: String
        switch outgoing {
        case .task:
            guard let instruction = unsentTaskInstruction else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.task(instruction, observation: screen)
        case .steer:
            guard let instruction = pendingSteer else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.steer(instruction, observation: screen)
        case let .continuation(extraFeedback):
            if let failure = drainedFailure, failedTurnsExhausted(failure, observation: observation) {
                pendingBatch = []
                ui.agentSaid("I stopped: commands kept failing. The last one, “\(failure.command)”, failed: \(failure.error)")
                finishTask()
                return
            }
            let progress = progressNotes(for: observation, afterBatch: pendingBatch)
            pendingBatch = []
            if progress.stop {
                ui.agentSaid("I stopped: the same steps kept repeating without changing anything.")
                finishTask()
                return
            }
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback() + extraFeedback + progress.notes)
            text = TurnMessage.continuation(observation: screen)
        case let .formatReminder(problems):
            // The next batch acts on this screen: the done check and the settle compare with it.
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.formatReminder(observation: screen, problems: problems)
        }

        let sentAt = ContinuousClock.now
        if var timing = taskTiming, timing.perceiveMs == nil {
            timing.perceiveMs = Self.milliseconds(timing.submittedAt.duration(to: sentAt))
            taskTiming = timing
        }
        do {
            try session.send(text: text, imageJPEG: observation.screenshotJPEG, priority: nil)
        } catch {
            fail(with: error)
            return
        }
        var gateScreen = observation
        gateScreen.screenshotJPEG = nil
        screenForGate = gateScreen

        switch outgoing {
        case .task: unsentTaskInstruction = nil
        case .steer: pendingSteer = nil
        case .continuation, .formatReminder: break
        }
        parser.reset()
        turn = TurnState(sentAt: sentAt, perceptionMs: perceptionMs, settleMs: settleMs)
        batchFailure = nil // `takeFeedback()` above also ended the executor's dropping.
        outstandingTurns += 1
        conversationTurns += 1
        lastActivity = Date()
        setWorkingPhase(.thinking)
    }

    /// In `.auto` mode a screenshot is taken up front only when the model asked for one.
    nonisolated static func screenshotUpFront(policy: ScreenshotPolicy, modelAsked: Bool) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto: return modelAsked
        }
    }

    /// Whether the message for `observation` should carry a screenshot.
    /// `.auto`: when the model asked, Accessibility is unavailable, or the element list (menu bar
    /// excluded) is sparser than `sparseThreshold` — typical of games, canvases and some web apps.
    nonisolated static func needsScreenshot(policy: ScreenshotPolicy, modelAsked: Bool, observation: ScreenObservation,
                                            sparseThreshold: Int) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto:
            if modelAsked || !observation.accessibilityAvailable { return true }
            let count = observation.elements.reduce(0) { $1.isMenuBarItem ? $0 : $0 + 1 }
            return count < sparseThreshold
        }
    }

    // MARK: Stream events

    private struct TurnState {
        var sentAt: ContinuousClock.Instant?
        var perceptionMs: Int?
        /// Time spent looking again after the first look, until the screen showed the last batch's effect.
        var settleMs: Int?
        var firstTokenMs: Int?
        var firstActionMs: Int?
        /// Text deltas arrived for the current message (so its full `assistant` copy must not run again).
        var deltasInMessage = false
        var sawDone = false
        var sawLook = false
        var wantScreenshot = false
        var sawUIAction = false
        /// Any command or prose (anything but invalid lines).
        var hadValidOutput = false
        var invalid: [String] = []
        /// Text of a CLI-generated (`<synthetic>`) message, usually an error notice.
        var syntheticText: String?
        /// The text of a `confirm` that is the latest command touching the UI: it stands in for the risk
        /// gate's question about the next command when it names the same step (`RiskGate.covers`).
        var lastConfirm: String?
        /// `done` or `look` ended the batch: later lines are not run (`look` means "show me first").
        var closedBy: String?
        var ignoredAfterEnd = 0
        /// A line was refused before it ran (a missing id, an unterminated quote, an invalid line after
        /// commands): later lines are not run, since they were planned on it.
        var halted = false
        /// Short descriptions of the lines not run because of `halted`.
        var notRun: [String] = []
        /// The target of an `open` in this batch: later commands probably go to that app.
        var openedApp: String?
        /// No command touching the UI came after that `open`. A later click or key may hand off to another
        /// app on purpose (Calendar's Join opens Zoom), so only then must the opened app be in front.
        var openIsLastUI = false
        /// The opened app the done check expects in front.
        var doneCheckApp: String? { openIsLastUI ? openedApp : nil }
        /// The commands of this turn that touch the UI (for spotting a batch that repeats without effect).
        var uiActions: [Action] = []
    }

    private func handle(_ event: ClaudeEvent) {
        switch event {
        case .messageStart:
            guard acceptingStream else { return }
            parser.reset()
            turn.deltasInMessage = false
        case let .textDelta(text):
            guard acceptingStream else { return }
            turn.deltasInMessage = true
            noteFirstToken()
            process(parser.feed(text))
        case .messageStop:
            guard acceptingStream else { return }
            process(parser.finish())
        case let .assistant(text, synthetic):
            guard acceptingStream else { return }
            if synthetic {
                turn.syntheticText = text
            } else if !turn.deltasInMessage, !text.isEmpty {
                // Partial messages are missing: run the complete message instead.
                noteFirstToken()
                process(parser.feed(text))
                process(parser.finish())
            }
        case let .result(result):
            handleResult(result)
        case .initialized, .blockStart, .controlResponse, .controlRequest, .other:
            break
        }
    }

    private func noteFirstToken() {
        if turn.firstTokenMs == nil {
            turn.firstTokenMs = Self.elapsedMilliseconds(since: turn.sentAt)
            if var timing = taskTiming, timing.modelMs == nil {
                timing.modelMs = turn.firstTokenMs
                taskTiming = timing
            }
        }
    }

    private func process(_ results: [ParseResult]) {
        for result in results {
            guard acceptingStream else { return } // A callback may have stopped or steered us.
            if let closedBy = turn.closedBy {
                turn.ignoredAfterEnd += 1
                agentLog.info("Ignored a line after \(closedBy, privacy: .public)")
                continue
            }
            switch result {
            case .action(.done):
                turn.hadValidOutput = true
                turn.sawDone = true
                turn.closedBy = "done"
            case let .action(.look(screenshot)):
                turn.hadValidOutput = true
                turn.sawLook = true
                turn.wantScreenshot = turn.wantScreenshot || screenshot
                turn.closedBy = "look"
            case let .action(action):
                if turn.halted {
                    turn.notRun.append(action.shortDescription)
                } else if batchFailure == nil, let problem = ElementTargetCheck.problem(for: action, in: screenForGate) {
                    turn.hadValidOutput = true // A command, just not one that can run: no format reminder.
                    turn.invalid.append("could not run '\(action.shortDescription)': \(problem)")
                    halt(command: action.shortDescription, error: problem)
                } else {
                    enqueue(action)
                }
            case let .prose(text):
                if turn.halted {
                    turn.notRun.append(text.truncatedForDisplay(40))
                } else {
                    enqueue(.say(text))
                }
            case let .invalid(line, reason):
                turn.invalid.append("could not run '\(line)': \(reason)")
                // Later lines may depend on this one: a half-typed message must not be sent by the next
                // `key enter`, and a step missing from the middle of a batch leaves the rest aimed wrong.
                if !turn.halted, turn.sawUIAction || reason == ActionParser.unterminatedQuoteReason {
                    halt(command: line.truncatedForDisplay(40), error: reason)
                }
            }
        }
    }

    /// Stops running the rest of the turn's lines and refuses its `done`.
    private func halt(command: String, error: String) {
        turn.halted = true
        if batchFailure == nil { batchFailure = (command, error) }
    }

    private func enqueue(_ action: Action) {
        turn.hadValidOutput = true
        if batchFailure != nil {
            // A command failed: the executor drops this one and reports it with the rest of the batch.
            executor.enqueue(action)
            return
        }
        if action.touchesUI {
            turn.sawUIAction = true
            turn.uiActions.append(action)
        }
        if turn.firstActionMs == nil { turn.firstActionMs = Self.elapsedMilliseconds(since: turn.sentAt) }
        // The prompt asks for `confirm` right before anything outward-facing or destructive; when the
        // model left it out, or its confirm names something else, ask the user anyway.
        if let question = RiskGate.riskQuestion(for: action, screen: screenForGate, openedApp: turn.openedApp),
           !confirmationSuppressed(openedApp: turn.openedApp),
           !(turn.lastConfirm.map { RiskGate.covers($0, question) } ?? false) {
            executor.enqueue(.confirm(question.text))
        }
        switch action {
        case let .confirm(text):
            turn.lastConfirm = text
        case let .open(target):
            turn.openedApp = target
            turn.openIsLastUI = true
            turn.lastConfirm = nil
        default:
            if action.touchesUI {
                turn.lastConfirm = nil
                turn.openIsLastUI = false
            }
        }
        executor.enqueue(action)
        setWorkingPhase(.acting)
    }

    private func handleResult(_ result: TurnResult) {
        guard outstandingTurns > 0 else { return }
        lastActivity = Date()
        if let tokens = result.conversationTokens, tokens > 0 { contextTokens = tokens }
        if ignoredTurns > 0 {
            // The result of a turn we interrupted.
            outstandingTurns -= 1
            ignoredTurns -= 1
            if ignoredTurns == 0, steerAwaitsInterruptedResult { sendPendingSteer() }
            return
        }
        if result.terminalReason == TurnResult.outputLimitReason {
            // The reply stopped at the output limit mid-line: running that line would run a cut-off command
            // (`click #1` of `click #12`, `type "hello wor`).
            let cutOff = parser.pending.trimmingCharacters(in: .whitespacesAndNewlines)
            parser.reset()
            if !cutOff.isEmpty {
                turn.invalid.append("your reply was cut off at the output limit, so its last line '\(cutOff)' was not run; keep replies short")
            }
        } else if result.isError {
            // The task ends: a half-received last line must not run.
            parser.reset()
        } else {
            process(parser.finish())
        }
        outstandingTurns -= 1
        let finished = turn
        let gen = generation

        // A CLI notice (e.g. "API Error: …") instead of any model output is a failure even if the
        // result isn't flagged as one.
        let onlyCLINotice = !(finished.syntheticText ?? "").isEmpty && !finished.hadValidOutput && finished.invalid.isEmpty
        if result.isError || onlyCLINotice {
            failTurn(result, syntheticText: finished.syntheticText)
            return
        }

        let metrics = TurnMetrics(firstTokenMs: finished.firstTokenMs, firstActionMs: finished.firstActionMs,
                                  turnMs: Self.elapsedMilliseconds(since: finished.sentAt),
                                  perceptionMs: finished.perceptionMs, settleMs: finished.settleMs)
        lastMetrics = metrics
        ui.agentMetrics(metrics)

        Task { [weak self, executor] in
            await executor.drain()
            self?.turnDrained(finished, generation: gen)
        }
    }

    /// Every command of the finished turn ran: decide whether to finish, pause or continue.
    private func turnDrained(_ finished: TurnState, generation gen: Int) {
        guard gen == generation else { return }
        // Read live: a command can fail during the drain, after `finished` was copied.
        let failure = batchFailure
        drainedFailure = nil
        if failure == nil, finished.sawUIAction {
            consecutiveFailedTurns = 0
            lastFailure = nil
        }
        if finished.sawDone, failure == nil {
            if finished.sawUIAction,
               DoneCheck.needsCheck(lastUIAction: finished.uiActions.last, openedApp: finished.doneCheckApp,
                                    focused: screenForGate?.elements.first(where: \.focused)) {
                verifyDone(finished, generation: gen)
            } else {
                finishTask()
            }
            return
        }
        let problems = finished.invalid + Self.skippedLineNotes(finished, failure: failure)
        let onlyInvalid = !finished.invalid.isEmpty && !finished.hadValidOutput
        guard (failure != nil && !onlyInvalid) || finished.sawUIAction || finished.sawLook
                || (onlyInvalid && formatRetries < 1) else {
            if onlyInvalid { ui.agentSaid("I couldn't turn Claude's reply into commands, so I stopped.") }
            // Only say/annotations/prose: the model answered.
            finishTask()
            return
        }
        let current = settings()
        guard stepCount < current.maxStepsPerTask else {
            ui.agentSaid("I paused after \(stepCount) steps. Say \"keep going\" to continue.")
            lastTaskHitStepLimit = true
            // "keep going" should still hear what the last batch did.
            finishTask(keepFeedback: true)
            return
        }
        stepCount += 1
        let outgoing: Outgoing
        if onlyInvalid {
            formatRetries += 1
            outgoing = .formatReminder(problems: problems)
        } else {
            outgoing = .continuation(extraFeedback: problems)
            // Judged with the screen read after the batch (`failedTurnsExhausted`), when it goes out.
            drainedFailure = failure
        }
        pendingBatch = finished.uiActions
        let batchEnded = ContinuousClock.now
        let firstLookMs = finished.sawUIAction ? max(0, current.settleDelayMs) : 0
        // Look again while the screen looks unchanged, unless nothing in the batch would show, a command
        // failed (the model hears about that anyway), or the element tree can't show the effect (a point
        // click or drag on a canvas, a sparse screen where pixels matter): those looks would only run to the cap.
        let sparse = screenForGate.map {
            Self.needsScreenshot(policy: .auto, modelAsked: false, observation: $0, sparseThreshold: current.sparseElementThreshold)
        } ?? true
        let settle = !onlyInvalid && failure == nil && SettleTracker.expectsVisibleChange(finished.uiActions)
            && SettleTracker.treeCanShowEffect(of: finished.uiActions, actedOnSparseScreen: sparse)
            ? (plan: continuationSettlePlan(after: finished.uiActions), batchEnded: batchEnded) : nil
        lookTask = Task { [weak self] in
            if firstLookMs > 0 {
                // Let the UI catch up before looking; a stop or steer abandons this via the generation.
                try? await Task.sleep(for: .milliseconds(firstLookMs))
            }
            guard let self, gen == self.generation else { return }
            await self.observeAndSend(outgoing, wantScreenshot: finished.wantScreenshot, generation: gen, settle: settle)
        }
    }

    /// Feedback about lines of the turn that were not run: after a refused line, and after `done` or `look`.
    private static func skippedLineNotes(_ finished: TurnState, failure: (command: String, error: String)?) -> [String] {
        var notes: [String] = []
        if !finished.notRun.isEmpty {
            notes.append("\(finished.notRun.count) later line(s) were not run because an earlier one could not run: "
                         + finished.notRun.prefix(5).joined(separator: "; "))
        }
        if finished.ignoredAfterEnd > 0, let closedBy = finished.closedBy {
            let advice = closedBy == "look" ? ": write commands after you see the new screen" : ""
            notes.append("\(finished.ignoredAfterEnd) line(s) after \(closedBy) were not run\(advice)")
        }
        if finished.sawDone, let failure {
            notes.append("your done was not accepted because “\(failure.command)” did not run; check the screen: if the "
                         + "earlier commands already did the task, reply with done alone; don't repeat a step that may have worked")
        }
        return notes
    }

    // MARK: Checking done

    /// A `done` after a click, Return or app `open`: look until the screen shows the effect (or a short
    /// timeout), then finish, or tell the model once why the done was not accepted. This is the turn's
    /// only settle: the first look comes `settleDelayMs` after the batch, and the timeout counts from there too.
    private func verifyDone(_ finished: TurnState, generation gen: Int) {
        let current = settings()
        let before = lastScreenFingerprint
        let batchEnded = ContinuousClock.now
        let firstLookMs = max(0, current.settleDelayMs)
        let lastUIAction = finished.uiActions.last
        let openedApp = finished.doneCheckApp
        // The app the executor's `open` actually brought forward: matched by pid, whatever its localized name.
        let openedPID = openedApp == nil ? nil : executor.openedAppPID
        let focused = screenForGate?.elements.first(where: \.focused)
        let threshold = current.sparseElementThreshold
        let plan = SettleTracker.Plan(recheckWaits: [doneCheckInterval], quiet: nil, cap: doneCheckTimeout)
        func refusal(_ observation: ScreenObservation) -> String? {
            DoneCheck.refusal(lastUIAction: lastUIAction, before: before, after: observation, openedApp: openedApp,
                              openedPID: openedPID, focused: focused, sparseThreshold: threshold)
        }
        lookTask = Task { [weak self] in
            if firstLookMs > 0 { try? await Task.sleep(for: .milliseconds(firstLookMs)) }
            guard let self, gen == self.generation else { return }
            guard let check = await self.settle(plan, baseline: before, batchEnded: batchEnded, first: nil, generation: gen,
                                                goal: { refusal($0) == nil }) else { return }
            guard let refusal = refusal(check.observation) else {
                self.finishTask()
                return
            }
            guard self.doneRefusals == 0 else {
                self.ui.agentSaid("I'm not certain the last step worked.")
                self.finishTask() // also drops the batch's feedback, so it can't reach the next task
                return
            }
            self.doneRefusals += 1
            self.stepCount += 1
            self.pendingBatch = [] // The refusal already says nothing changed.
            let feedback = ["You wrote done, but \(refusal). Look at the screen: if the task already took effect, reply "
                            + "with done alone; otherwise try another way. Don't repeat a send or submit that may have worked."]
            let outgoing = Outgoing.continuation(extraFeedback: feedback + finished.invalid
                                                 + Self.skippedLineNotes(finished, failure: nil))
            if Self.needsScreenshot(policy: current.screenshotPolicy, modelAsked: false, observation: check.observation,
                                    sparseThreshold: current.sparseElementThreshold) {
                // The check looked without a screenshot; this message should carry one.
                await self.observeAndSend(outgoing, wantScreenshot: false, generation: gen)
            } else {
                let readMs = Self.milliseconds(check.lastReadStarted.duration(to: ContinuousClock.now))
                self.send(outgoing, observation: check.observation, perceptionMs: readMs)
            }
        }
    }

    /// Ends the task. The executor's leftover feedback (results, failures, skip notes) is dropped so it can't
    /// reach an unrelated next task's first screen, unless `keepFeedback` (the step-limit pause, where
    /// "keep going" continues the same work).
    private func finishTask(keepFeedback: Bool = false) {
        if !keepFeedback { _ = executor.takeFeedback() }
        discardPrefetch()
        executor.isPaused = false
        phase = .idle
        ui.agentActivity(nil)
        // The step-limit pause (keepFeedback) is not an ending: the task may continue.
        if !keepFeedback { ui.agentTaskFinished(successfully: true) }
        logTurnTiming()
    }

    /// Emits the one summary line for the task that just ended (if one was running).
    private func logTurnTiming() {
        guard let timing = taskTiming else { return }
        taskTiming = nil
        let totalMs = Self.milliseconds(timing.submittedAt.duration(to: ContinuousClock.now))
        let firstActionMs = timing.firstActionAt.map { Self.milliseconds(timing.submittedAt.duration(to: $0)) }
        onTurnLog?("turn: perceive=\(Self.secondsText(timing.perceiveMs)) model=\(Self.secondsText(timing.modelMs)) "
            + "first-action=\(Self.secondsText(firstActionMs)) total=\(Self.secondsText(totalMs))")
    }

    private static func secondsText(_ ms: Int?) -> String {
        guard let ms else { return "-" }
        return String(format: "%.2f", Double(ms) / 1000)
    }

    // MARK: Failures

    private func failTurn(_ result: TurnResult, syntheticText: String?) {
        let synthetic = syntheticText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An API model (HTTPModelSession): its message names the provider and what to fix. Provider details
        // in it ("requested 140123 tokens", "authorization") must not turn it into a Claude Code sign-in error.
        if result.terminalReason == TurnResult.modelAPIErrorReason {
            let text = (result.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            endTaskWithError(text.isEmpty ? (synthetic.isEmpty ? "The model returned an error" : synthetic) : text)
            return
        }
        let lowered = synthetic.lowercased()
        let isAuth = result.looksLikeAuthError || lowered.contains("login") || lowered.contains("log in")
            || lowered.contains("auth")
        let message: String
        let apiKeyText = [result.text ?? "", synthetic].first { $0.localizedCaseInsensitiveContains("api key") }
        if isAuth, let apiKeyText, !apiKeyText.isEmpty {
            // An API model (MiniMax, …): its own message names the provider and where to fix the key.
            message = apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if isAuth {
            message = "Claude Code rejected its sign-in. Open Terminal, run claude, and sign in again."
        } else if let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            message = text
        } else if !synthetic.isEmpty {
            message = synthetic
        } else {
            message = "Claude returned an error"
        }
        endTaskWithError(message)
    }

    private func fail(with error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        endTaskWithError(message)
    }

    private func endTaskWithError(_ message: String) {
        generation += 1
        cancelLook()
        discardPrefetch()
        executor.cancelAll()
        _ = executor.takeFeedback()
        executor.isPaused = false
        clearSteer()
        unsentTaskInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        ui.agentError(message)
        phase = .error(message)
        ui.agentActivity(nil)
        ui.agentTaskFinished(successfully: false)
        logTurnTiming()
    }

    private func sessionTerminated(_ stderrTail: String?) {
        resetConversation()
        launchSettings = nil
        guard phase.isBusy else { return }
        var message = "Claude Code stopped unexpectedly."
        if let tail = stderrTail?.trimmingCharacters(in: .whitespacesAndNewlines), !tail.isEmpty {
            message += " " + String(tail.suffix(400))
        }
        endTaskWithError(message)
    }

    // MARK: Helpers

    /// Forget the turn counters of the previous CLI process (after a restart or exit). Callers only
    /// do this while no task is mid-flight (it is ending, or a new one is starting).
    private func resetConversation() {
        discardPrefetch()
        conversationTurns = 0
        contextTokens = 0
        lastTaskHitStepLimit = false
        lastActivity = nil
        outstandingTurns = 0
        ignoredTurns = 0
    }

    /// Sets a working phase, or records it to restore after a confirmation. A pause stays until
    /// `userResumed()` (or a steer) moves on.
    private func setWorkingPhase(_ newPhase: AgentPhase) {
        switch phase {
        case .paused: break
        case .confirming: phaseBeforeConfirm = newPhase
        default: phase = newPhase
        }
    }

    static func sameLaunchSettings(_ a: AgentSettings, _ b: AgentSettings) -> Bool {
        a.model == b.model && a.effort == b.effort && a.customInstructions == b.customInstructions
            && a.claudePath == b.claudePath
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant?) -> Int? {
        start.map { milliseconds($0.duration(to: ContinuousClock.now)) }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}
