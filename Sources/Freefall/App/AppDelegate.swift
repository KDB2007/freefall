import AppKit
import Combine
import FreefallCore
import os

/// Wires the components together. Owns every long-lived object.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "app.freefall", category: "app")
    private let settings = AppSettings.shared

    private var permissions: PermissionsManager!
    private var perception: PerceptionEngine!
    private var overlay: OverlayController!
    private var executor: ActionExecutor!
    private var panel: CommandPanelController!
    private var speaker: ReplySpeaker!
    private var uiFanout: AgentUIFanout!
    private var session: ModelSessionRouter!
    private let apiKeys = APIKeyStore.shared
    private var agent: AgentController!
    private var speech: SpeechService!
    private var soundCues: SoundCues!
    /// Evidence model routing decides on; updated as tasks finish, read before each new task.
    private var routingEvidence = RoutingEvidence()
    private var activity: UserActivityMonitor!
    private var hotKey: GlobalHotKey?
    private var statusItem: StatusItemController!
    private var settingsWindow: SettingsWindowController!
    private var onboarding: OnboardingWindowController?

    private var cancellables = Set<AnyCancellable>()
    private var annotationFadeTask: Task<Void, Never>?
    /// Conversation mode: the pending mic auto-off, and whether the last phase was busy.
    private var conversationTask: Task<Void, Never>?
    private var wasBusy = false
    /// Speech partial debounce for the speculative observation prefetch: at most one per utterance
    /// and one per couple of seconds.
    private var prefetchedThisUtterance = false
    private var lastSpeechPrefetch: ContinuousClock.Instant?
    /// When a reply was last stopped (or cut off by barge-in), so residual partials from the
    /// recognizer can be ignored briefly while the synthesizer's echo fades.
    private var speakerStoppedAt: ContinuousClock.Instant?
    private static let echoGuardWindow: Duration = .milliseconds(250)

    /// The auto-detected `claude` binary. Detection can ask a login shell (up to several seconds),
    /// so it only runs off the main thread; the session's launch config just reads the result.
    private var detectedClaudePath: String?
    private var claudeLookup: Task<Void, Never>?

    /// The API model the HTTP backend's conversation started with (and its provider), so a model picked
    /// in the middle of a task applies to the next task instead of the rest of this one.
    private var launchedAPI: (presetID: String, config: HTTPModelConfig)?
    /// Whether the panel shows a setup hint, and when it was last re-checked because the panel opened
    /// or a task ended.
    private var showsSetupHint = false
    private var lastHintRefresh: ContinuousClock.Instant?

    // MARK: Launch

    /// The user's own app notes: ~/Library/Application Support/Freefall/AppNotes.json, `{"bundle.id": "note"}`.
    private static func loadAppNotes() {
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let url = support.appendingPathComponent("Freefall/AppNotes.json")
            if let data = try? Data(contentsOf: url) {
                AppNotes.custom = AppNotes.parse(data)
            }
        }
        PlaybookStore.shared.load()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        Self.loadAppNotes()

        #if !DEBUG
        // The debug modes act with the app's own Accessibility and Screen Recording permissions and use the
        // saved keys, so a release build never runs them: any process could otherwise launch the app with
        // flags to read the screen, operate the Mac or send a key elsewhere. Build with `swift run` to use them.
        if let flag = DebugOptions.modeFlags.first(where: arguments.contains) {
            FileHandle.standardError.write(Data("\(flag) is only available in debug builds: swift run Freefall \(flag) …\n".utf8))
            exit(2)
        }
        #endif

        if arguments.contains("--bench") {
            Task { [settings] in
                let code = await LatencyBench.run(arguments: arguments, settings: settings)
                exit(code)
            }
            return
        }
        if arguments.contains("--list-models") {
            Task { [settings] in exit(await ModelListing.run(arguments: arguments, settings: settings)) }
            return
        }
        // The snapshot must never touch the Keychain (it could show a password prompt nobody answers).
        if arguments.contains("--panel-snapshot") { apiKeys.usesKeychain = false }

        permissions = PermissionsManager()
        perception = PerceptionEngine(settings: settings)
        overlay = OverlayController()
        executor = ActionExecutor(resolver: perception, overlay: overlay, settings: settings)
        executor.onOutcome = { bundleID, command, succeeded, error in
            PlaybookStore.shared.record(bundleID: bundleID, command: command, succeeded: succeeded, error: error)
        }

        // Debug modes that run the agent without the panel (so they never read other providers' keys).
        if arguments.contains("--dry-run") {
            let task = DebugOptions.value(after: "--dry-run", in: arguments) ?? "What's on my screen?"
            let options = DebugOptions(arguments: arguments)
            perception.start()
            Task { [settings, perception] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let perception else { exit(1) }
                exit(await DryRun.run(task: task, options: options, settings: settings, perception: perception))
            }
            return
        }
        if arguments.contains("--run-task") {
            perception.start()
            Task { [settings, perception, executor, permissions] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let perception, let executor, let permissions else { exit(1) }
                exit(await TaskRunner.run(arguments: arguments, settings: settings, perception: perception,
                                          executor: executor, permissions: permissions))
            }
            return
        }

        panel = CommandPanelController(settings: settings)
        speaker = ReplySpeaker(settings: settings)
        speech = SpeechService(settings: settings)
        speech.preloadIfNeeded() // Background-load the local Whisper model if that's the resolved engine.
        soundCues = SoundCues(settings: settings)
        uiFanout = AgentUIFanout(panel: panel, speaker: speaker, speech: speech, soundCues: soundCues)
        uiFanout.onTaskFinished = { [weak self] successfully in
            self?.routingTaskFinished(successfully: successfully)
        }
        uiFanout.onMetrics = { [weak self] metrics in
            self?.routingEvidence.lastTurnMs = metrics.turnMs
        }

        let settings = self.settings
        // Runs on the main actor at launch and on every hotkey press, so it must never block.
        session = ModelSessionRouter(
            wantsAPI: { settings.effectiveAPIPreset != nil },
            makeClaude: { [weak self] in ClaudeSession(configProvider: { [weak self] in self?.claudeLaunchConfig() }) },
            makeHTTP: { [weak self] in HTTPModelSession(configProvider: { [weak self] in self?.httpSessionConfig() }) },
            wantsOpenCode: { settings.effectiveAPIPreset?.backend == .openCode },
            makeOpenCode: { [weak self] in OpenCodeSession(configProvider: { [weak self] in self?.httpSessionConfig() }) })
        agent = AgentController(session: session, perception: perception, executor: executor, ui: uiFanout,
                                settings: { settings.agentSettings })
        // Instant shortcuts go to the app in front. When that is Freefall itself (after Settings), the
        // keys would land here: nil sends the request to the model, which hands activation back first.
        agent.frontmostBundleID = {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return app.bundleIdentifier
        }
        // nil above also means "unknown", which still lets global shortcuts run: tell Freefall apart.
        agent.frontmostIsSelf = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        }
        // An `open` in a batch switches the per-app confirmation policy to the app it opens.
        agent.bundleIDForOpenTarget = { target in
            let query = target.trimmingCharacters(in: .whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "\"'`“”‘’")))
            guard !query.isEmpty else { return nil }
            let lowered = query.lowercased()
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier?.lowercased() == lowered || $0.localizedName?.lowercased() == lowered
            }), let bundle = app.bundleIdentifier {
                return bundle
            }
            // A bundle id can be resolved even when the app isn't running yet; an app name
            // that isn't running stays unknown, so the previous app's trust is not applied.
            guard query.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) else { return nil }
            return Bundle(url: url)?.bundleIdentifier
        }
        // Speculative observation during speech backs off while the user may be typing a password.
        agent.secureInputEnabled = { SecureInput.isEnabled }
        agent.onPrefetchLog = { ActivityLog.append($0) }
        agent.onTurnLog = { ActivityLog.append($0) }

        perception.start()

        if arguments.contains("--dump-screen") {
            dumpScreenAndExit()
            return
        }
        if let base = DebugOptions.value(after: "--panel-snapshot", in: arguments) {
            Task { await self.runSnapshots(base: base) }
            return
        }
        // Finding the binary can mean asking a login shell (seconds): do it off the main thread now.
        locateClaudeInBackground()

        panel.delegate = self
        panel.setModel(settings.model)

        agent.onPhaseChange = { [weak self] phase in self?.agentPhaseChanged(phase) }
        uiFanout.onTaskStarted = { [weak self] in self?.taskStarted() }

        wireSpeech()
        wireActivityMonitor()
        registerHotKey()
        observeSettings()

        statusItem = StatusItemController(
            hotKeyName: settings.hotKey.displayName,
            onShowPanel: { [weak self] in self?.showPanel() },
            onStopTask: { [weak self] in self?.stopTask() },
            onNewConversation: { [weak self] in self?.newConversation() },
            onSettings: { [weak self] in self?.settingsWindow.show() },
            onSetup: { [weak self] in self?.showOnboarding() },
            onQuit: { NSApp.terminate(nil) }
        )

        settingsWindow = SettingsWindowController(
            settings: settings,
            claudeStatus: { await ClaudeCLI.status(override: settings.claudePath) },
            permissions: permissions,
            smokeTest: { [settings, perception] in
                guard let perception else { return (false, "Perception is not ready yet.") }
                var lines: [String] = []
                let code = await DryRun.run(
                    task: "What is the frontmost app? Reply with exactly one say line naming it.",
                    options: DebugOptions(arguments: []), settings: settings, perception: perception,
                    sink: { lines.append($0) })
                return (code == 0, lines.joined(separator: "\n"))
            }
        )

        let needsSetup = !settings.hasCompletedOnboarding
            || PermissionKind.allCases.contains { $0.isRequired && permissions.state($0) != .granted }
        if needsSetup {
            showOnboarding()
        } else {
            showPanel()
        }

        Task { await refreshClaudeStatus() }

        // Spawn the Claude Code process now so the first instruction doesn't pay its startup cost
        // (or as soon as the background lookup finds the binary). This sends nothing to the model
        // and uses no tokens.
        agent.prewarm()
    }

    func applicationWillTerminate(_ notification: Notification) {
        speech?.stop()
        speaker?.stop()
        activity?.stop()
        perception?.stop()
        session?.shutdown()
        hotKey?.unregister()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    // MARK: Panel

    private func showPanel() {
        panel.focusInput()
        agent.prewarm()
        session.warmUp()
        refreshSetupHintIfStale()
    }

    /// The global shortcut. Hides the panel only when it already has the keyboard; when it is on
    /// screen but unfocused (the agent or the user clicked into another app), the user wants to type.
    /// A pending confirmation is never hidden this way (hiding declines it): the bar is focused instead.
    private func togglePanel() {
        if panel.isVisible && panelIsKey && !panel.hasPendingConfirmation {
            panel.hide()
        } else {
            showPanel()
        }
    }

    /// Every stop (the bar's Stop, Esc twice anywhere, the menu's Stop Task) goes through here. The bar stays open.
    private func stopTask() {
        panel.noteStopRequested()
        agent.stop()
    }

    /// Whether the command panel is the key window. CommandPanelController keeps its window private;
    /// it is the app's only non-activating panel.
    private var panelIsKey: Bool {
        NSApp.windows.contains { $0.isKeyWindow && $0.styleMask.contains(.nonactivatingPanel) }
    }

    private func newConversation() {
        agent.newConversation()
        overlay.clearAnnotations()
        overlay.hideAgentCursor()
        panel.setLiveTranscript(nil)
    }

    private func showOnboarding() {
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { [settings] in await ClaudeCLI.status(override: settings.claudePath) },
            permissions: permissions,
            hotKeyName: settings.hotKey.displayName
        )
        controller.onFinish = { [weak self] in
            guard let self else { return }
            self.onboarding = nil
            // Screen Recording may have just been granted: restart capture.
            self.perception.stop()
            self.perception.start()
            Task { await self.refreshClaudeStatus() }
            self.showPanel()
        }
        onboarding = controller
        controller.show()
    }

    private func refreshClaudeStatus() async {
        if let preset = settings.apiPreset {
            if let problem = settings.apiSetupProblem(keys: apiKeys) {
                setSetupHint(problem.replacingOccurrences(of: "in Freefall Settings.",
                                                                with: "in Freefall Settings (menu bar icon → Settings)."))
                return
            }
            setSetupHint(nil)
            if preset.backend == .openCode {
                let model = settings.model
                let executable = await OpenCodeCLI.resolve()
                if executable == nil, settings.model == model {
                    setSetupHint("OpenCode isn't installed. Get it from opencode.ai, or pick another provider in Freefall Settings.")
                } else if settings.model == model {
                    session.warmUp() // Start OpenCode now: its first launch takes a moment.
                }
                return
            }
            if preset.isLocal { await checkLocalServer(preset) }
            return
        }
        let model = settings.model
        let status = await ClaudeCLI.status(override: settings.claudePath)
        // The lookup can take seconds; a provider picked meanwhile has its own hint.
        guard settings.model == model else { return }
        if !status.isInstalled {
            setSetupHint("Claude Code isn't installed. Install it from claude.com/claude-code, then run claude in Terminal once to sign in.")
        } else if !status.loggedIn {
            setSetupHint("Claude Code isn't signed in. Run claude in Terminal once and sign in there.")
        } else {
            setSetupHint(nil)
        }
    }

    private func setSetupHint(_ hint: String?) {
        showsSetupHint = hint != nil
        panel.setSetupHint(hint)
    }

    /// While a setup hint is shown, re-checks it (at most every few seconds) when the panel opens or a task
    /// ends, so a hint like "Ollama isn't reachable" goes away once the server runs, without waiting for a
    /// settings change.
    private func refreshSetupHintIfStale() {
        guard showsSetupHint else { return }
        let now = ContinuousClock.now
        if let last = lastHintRefresh, last.duration(to: now) < .seconds(5) { return }
        lastHintRefresh = now
        Task { await refreshClaudeStatus() }
    }

    // MARK: API models

    /// Configuration for the selected API model (any provider preset, with the user's base URL and
    /// screenshot choice), or nil when a Claude Code model is selected. The key comes from the Keychain
    /// (cached in memory).
    private func apiModelConfig() -> HTTPModelConfig? {
        settings.selectedAPIConfig(keys: apiKeys)
    }

    /// The HTTP backend's configuration. A new conversation (the router starting or restarting the backend)
    /// takes the selected model. Turns of a running task keep the provider and model the conversation
    /// started with, even if another one was picked meanwhile: AgentController switches backends only
    /// between tasks, and the history (screenshots included) belongs to the old model. Only the key is
    /// read again, so a replaced key still applies.
    private func httpSessionConfig() -> HTTPModelConfig? {
        let current = apiModelConfig()
        let currentPresetID = settings.effectiveAPIPreset?.id
        if !session.isLaunchingAPI, agent.phase.isBusy, let launched = launchedAPI,
           currentPresetID != launched.presetID || current?.model != launched.config.model
            || current?.baseURL != launched.config.baseURL {
            var pinned = launched.config
            pinned.apiKey = apiKeys.key(for: launched.presetID)
            return pinned
        }
        launchedAPI = current.flatMap { config in currentPresetID.map { ($0, config) } }
        return current
    }

    /// A local server (Ollama, LM Studio) that isn't running gets a hint now rather than an error on the
    /// first task. Only asks this Mac (or the user's own server); the hint is dropped if the model changed.
    private func checkLocalServer(_ preset: ModelPreset) async {
        guard let config = apiModelConfig() else { return }
        let model = settings.model
        do {
            _ = try await HTTPModelSession.listModels(config)
        } catch {
            guard settings.model == model else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            setSetupHint("\(preset.title) isn't reachable: \(message)")
        }
    }

    // MARK: Claude binary

    /// The session's launch configuration. Never blocks: it uses the path override or the binary
    /// already found. Otherwise it starts a background lookup and returns nil; the lookup pre-warms
    /// the agent once it finds Claude Code.
    private func claudeLaunchConfig() -> ClaudeLaunchConfig? {
        var agentSettings = settings.agentSettings
        guard let path = knownClaudePath(override: agentSettings.claudePath) else {
            locateClaudeInBackground()
            return nil
        }
        // An executable override makes ClaudeCLI skip auto-detection.
        agentSettings.claudePath = path
        return ClaudeCLI.makeLaunchConfig(settings: agentSettings)
    }

    /// The override when it names an executable file, else the detected binary (only `stat` calls).
    private func knownClaudePath(override: String) -> String? {
        let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let path = (trimmed as NSString).expandingTildeInPath
            if Self.isExecutableFile(path) { return path }
        }
        guard let detected = detectedClaudePath else { return nil }
        if Self.isExecutableFile(detected) { return detected }
        detectedClaudePath = nil // Moved or uninstalled: look again.
        return nil
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// Auto-detects Claude Code off the main thread (one lookup at a time), then pre-warms the agent.
    private func locateClaudeInBackground() {
        guard claudeLookup == nil else { return }
        claudeLookup = Task { [weak self] in
            let path = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: ClaudeCLI.locate(override: ""))
                }
            }
            guard let self else { return }
            self.claudeLookup = nil
            self.detectedClaudePath = path
            if path != nil { self.agent.prewarm() }
        }
    }

    /// Sends an instruction to the agent. If Claude Code is still being located (just after launch)
    /// and is needed to start, waits for that first so the task doesn't fail with "not found".
    private func submitToAgent(_ text: String, source: InputSource) {
        applyRoutingForNewTask()
        guard settings.effectiveAPIPreset == nil, let lookup = claudeLookup, !session.isRunning,
              knownClaudePath(override: settings.claudePath) == nil
        else {
            agent.submit(text, source: source)
            return
        }
        Task { [weak self] in
            await lookup.value
            self?.agent.submit(text, source: source)
        }
    }

    /// Model routing: before a *new* task (never mid-task, never for a steer), pick the
    /// model tier from recent evidence and set it as this task's override. The agent loop
    /// then launches/restarts the right backend through the normal launch-settings change.
    private func applyRoutingForNewTask() {
        guard settings.modelRoutingEnabled, !agent.phase.isBusy else { return }
        let tier = RoutingPolicy.decide(evidence: routingEvidence, enabled: true)
        let target = RoutingPolicy.resolveModel(tier: tier, standardModel: settings.model,
                                                fastModel: settings.routingFastModel)
        settings.routedModelOverride = target == settings.model ? nil : target
        ActivityLog.append("routing: \(tier) -> \(target) (failures=\(routingEvidence.consecutiveFailures) stepLimit=\(routingEvidence.lastTaskHitStepLimit) lastTurnMs=\(routingEvidence.lastTurnMs.map(String.init) ?? "?"))")
    }

    /// A task ended: fold its outcome into the routing evidence and clear the override so
    /// the next task starts from the user's selected model unless routing picks again.
    private func routingTaskFinished(successfully: Bool) {
        if successfully {
            routingEvidence.consecutiveFailures = 0
        } else {
            routingEvidence.consecutiveFailures += 1
        }
        routingEvidence.lastTaskHitStepLimit = agent.lastTaskHitStepLimit
        settings.routedModelOverride = nil
    }

    // MARK: Agent state

    private func agentPhaseChanged(_ phase: AgentPhase) {
        let taskEnded = wasBusy && !phase.isBusy
        wasBusy = phase.isBusy
        activity.agentActive = phase.isBusy
        statusItem?.setBusy(phase.isBusy)
        overlay.setWorking(phase.isBusy && phase != .paused)
        switch phase {
        case .idle:
            overlay.hideAgentCursor()
            scheduleAnnotationFadeIfNeeded()
            refreshSetupHintIfStale()
        case .error:
            overlay.hideAgentCursor()
            Task { await refreshClaudeStatus() }
        default:
            annotationFadeTask?.cancel()
        }
        if taskEnded { conversationTaskEnded() }
    }

    private func taskStarted() {
        annotationFadeTask?.cancel()
        overlay.clearAnnotations()
    }

    /// With "keep drawings" off, drawings fade a few seconds after the task ends.
    private func scheduleAnnotationFadeIfNeeded() {
        annotationFadeTask?.cancel()
        guard !settings.keepAnnotations else { return }
        annotationFadeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.overlay.clearAnnotations()
        }
    }

    // MARK: Voice

    private func wireSpeech() {
        speech.onPartial = { [weak self] text in
            guard let self else { return }
            if text.isEmpty {
                self.panel.setLiveTranscript(nil)
                self.prefetchedThisUtterance = false
                return
            }
            // Barge-in: the user started talking over a reply, so silence it immediately.
            if self.speaker.isSpeaking {
                self.speaker.stop()
                self.speakerStoppedAt = ContinuousClock.now
                return
            }
            // Ignore residual partials just after a reply stops: the recognizer may still be
            // transcribing Freefall's own voice.
            if let stoppedAt = self.speakerStoppedAt,
               stoppedAt.duration(to: .now) < Self.echoGuardWindow {
                return
            }
            self.speakerStoppedAt = nil
            self.panel.setLiveTranscript(text)
            // Start observing the screen while the user is still talking, at most once per
            // utterance and once every couple of seconds. `prefetchForSpeech` itself no-ops
            // while busy or in secure input.
            guard self.speech.isListening, !self.prefetchedThisUtterance else { return }
            let now = ContinuousClock.now
            if let last = self.lastSpeechPrefetch, last.duration(to: now) < .seconds(2) { return }
            self.prefetchedThisUtterance = true
            self.lastSpeechPrefetch = now
            self.agent.prefetchForSpeech()
        }
        speech.onUtterance = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            // Defensive barge-in and echo guard: never submit speech captured while/just after
            // a reply was playing.
            if self.speaker.isSpeaking {
                self.speaker.stop()
                self.speakerStoppedAt = ContinuousClock.now
            }
            if let stoppedAt = self.speakerStoppedAt,
               stoppedAt.duration(to: .now) < Self.echoGuardWindow {
                return
            }
            self.speakerStoppedAt = nil
            self.prefetchedThisUtterance = false
            self.panel.setLiveTranscript(nil)
            self.panel.voiceCommitted(trimmed)
            if self.agent.phase.isBusy, VoiceIntent.classify(trimmed) == .abort {
                self.stopTask()
            } else {
                self.submitToAgent(trimmed, source: .voice)
            }
            self.scheduleConversationExpiry()
        }
        speech.onLevel = { [weak self] level in self?.panel.setVoiceLevel(level) }
        speech.onError = { [weak self] message in
            guard let self else { return }
            self.panel.setListening(false)
            self.panel.agentError(message)
        }
    }

    private func toggleVoice() {
        if speech.isListening {
            // Send what was heard but not yet committed (the user may click off right after speaking).
            conversationTask?.cancel()
            speech.stopAndCommit()
            panel.setListening(false)
            panel.setLiveTranscript(nil)
        } else {
            speaker.stop()
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.speech.start()
                    self.panel.setListening(true)
                    self.scheduleConversationExpiry()
                    self.agent.prewarm()
                    self.session.warmUp() // The session may already be running: still open the API connection.
                } catch {
                    self.panel.setListening(false)
                    self.panel.agentError(error.localizedDescription)
                }
            }
        }
    }

    // MARK: Conversation mode

    /// A task ended (done or error) while conversation mode is on: keep the microphone
    /// open so the next thing the user says is the next instruction, no hotkey needed.
    /// Starts listening only when the bar is on screen - a hidden bar stays hidden.
    private func conversationTaskEnded() {
        guard settings.conversationMode else { return }
        scheduleConversationExpiry()
        guard panel.isVisible, !speech.isListening else { return }
        Task { [weak self] in
            guard let self else { return }
            // Let the final spoken reply finish before the microphone opens: stopping the speaker
            // here cut off the reply when "Speak replies" was on.
            while self.speaker.isSpeaking, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, self.settings.conversationMode, !self.speech.isListening,
                  !self.agent.phase.isBusy else { return }
            do {
                try await self.speech.start()
                self.panel.setListening(true)
                self.agent.prewarm()
                self.session.warmUp()
            } catch {
                self.panel.setListening(false)
                ActivityLog.append("conversation: could not start listening: \(error.localizedDescription)")
            }
        }
    }

    /// Renews the conversation window: the mic turns itself off after this long without
    /// a finished task or a spoken instruction. No-op unless conversation mode is on.
    private func scheduleConversationExpiry() {
        guard settings.conversationMode else { return }
        conversationTask?.cancel()
        conversationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, !Task.isCancelled, self.settings.conversationMode,
                  self.speech.isListening, !self.agent.phase.isBusy else { return }
            self.speech.stop()
            self.panel.setListening(false)
            self.panel.setLiveTranscript(nil)
        }
    }

    // MARK: User activity

    private func wireActivityMonitor() {
        activity = UserActivityMonitor()
        activity.onUserTakeover = { [weak self] in
            guard let self, self.settings.pauseOnUserInput else { return }
            self.agent.userTookOver()
        }
        activity.onUserIdle = { [weak self] in
            guard let self, self.agent.phase == .paused else { return }
            self.agent.userResumed()
        }
        activity.onDoubleEscape = { [weak self] in
            guard let self, self.agent.phase.isBusy else { return }
            self.stopTask()
        }
        activity.start()
    }

    // MARK: Hotkey & settings

    private func registerHotKey() {
        hotKey?.unregister()
        hotKey = GlobalHotKey(preset: settings.hotKey) { [weak self] in self?.togglePanel() }
        if hotKey == nil {
            log.error("Could not register global shortcut \(self.settings.hotKey.displayName, privacy: .public)")
            panel.agentError("The shortcut \(settings.hotKey.displayName) is used by another app. Pick another one in Settings.")
        }
    }

    private func observeSettings() {
        // Anything that changes how the Claude process is launched restarts it (between tasks).
        // API models read their configuration (base URL, screenshots) at the start of every turn; a provider
        // or model switch restarts the session so the next task uses the new backend.
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$effort.map { _ in () }.eraseToAnyPublisher(),
            settings.$customInstructions.map { _ in () }.eraseToAnyPublisher(),
            settings.$claudePath.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerImageModes.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(6)
        .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
        .sink { [weak self] in
            guard let self else { return }
            self.panel.setModel(self.settings.model)
            self.agent.settingsChanged()
            Task { await self.refreshClaudeStatus() }
        }
        .store(in: &cancellables)

        // A saved or removed API key changes the setup hint (each request reads the key itself).
        apiKeys.$revision
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async { Task { await self.refreshClaudeStatus() } }
            }
            .store(in: &cancellables)

        settings.$hotKey
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] preset in
                guard let self else { return }
                // @Published fires before the stored value changes; register on the next tick.
                DispatchQueue.main.async {
                    self.registerHotKey()
                    self.statusItem?.updateHotKeyName(preset.displayName)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Debug

    /// `Freefall --panel-snapshot <prefix>`: renders the command bar in every state, in light and dark
    /// appearance, to <prefix>-<state>-<light|dark>.png, then Settings and onboarding with API providers
    /// selected, to <prefix>-<state>.png, and quits. Settings and onboarding use a throwaway defaults domain
    /// (the user's settings are never changed) and no Keychain access. Nothing here reads the screen or
    /// calls the agent or speech: the panel is driven through its AgentUI methods, and the confirmation
    /// is always declined.
    private func runSnapshots(base: String) async {
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func save(_ name: String, _ render: (URL) -> String) {
            print(name + ": " + render(URL(fileURLWithPath: base + "-" + name + ".png")))
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let settle = 0.7
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            func shot(_ state: String) { save("\(state)-\(appearanceName)") { panel.debugSnapshot(to: $0) } }

            panel.debugReset()
            panel.setModel(settings.model)
            panel.show()
            panel.resignKeyFocus()
            await pause(settle)
            shot("resting")

            panel.focusInput()
            await pause(settle)
            shot("typing-empty")

            panel.debugSetInput("open my calendar and find a free hour")
            await pause(settle)
            shot("typing-draft")
            // A draft keeps the typing layout after focus leaves.
            panel.resignKeyFocus()
            await pause(settle)
            shot("typing-draft-unfocused")
            panel.focusInput()

            panel.debugSetInput("")
            panel.setSetupHint("Claude Code isn't signed in. Run `claude` in Terminal once and sign in there.")
            await pause(settle)
            shot("typing-hint")
            panel.setSetupHint(nil)

            panel.setListening(true)
            for index in 0..<20 { panel.setVoiceLevel(Float(0.2 + 0.6 * Double(index) / 19)) }
            panel.setLiveTranscript("open my calendar and")
            await pause(settle)
            shot("listening")
            panel.setListening(false)
            panel.setLiveTranscript(nil)

            panel.resignKeyFocus()
            panel.voiceCommitted("open my calendar and add lunch with Sam on Friday")
            await pause(settle)
            shot("transcribing")

            panel.agentTaskStarted("open Messages and tell Alex I'll be there at 6")
            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Click #12 “Send”")
            await pause(settle)
            shot("working")

            panel.agentActivity(nil)
            panel.agentPhaseChanged(.thinking)
            await pause(settle)
            shot("working-thinking")

            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Type #8 “See you at 6”")
            panel.focusInput()
            await pause(settle)
            shot("steering")
            panel.resignKeyFocus()

            panel.agentSaid("I found your conversation with Alex in Messages and I'm typing your reply now. I'll ask before sending it.")
            await pause(settle)
            shot("working-reply")

            panel.agentPhaseChanged(.paused)
            await pause(settle)
            shot("paused")

            panel.agentPhaseChanged(.confirming)
            let confirmation = Task { await self.panel.agentConfirm("Send “See you at 6” to Alex in Messages?") }
            await pause(settle)
            shot("confirm")
            panel.focusInput()
            await pause(settle)
            shot("confirm-key")
            panel.debugDeclineConfirmation()
            print("confirm answered: \(await confirmation.value)")
            panel.resignKeyFocus()

            // The state from a failed OpenCode task: the instruction, then an error that must be readable.
            panel.agentTaskStarted("open Safari and search for the weather")
            panel.setModel("opencode/deepseek-v4.1-flash-free")
            panel.agentError("OpenCode's free usage limit is reached for now. Try again later, pick another provider in Freefall Settings, or subscribe to OpenCode Go.")
            panel.agentPhaseChanged(.error("limit"))
            await pause(settle)
            shot("error")
            // Focused: the field takes the top row and the red glyph stays in the glyph column.
            panel.focusInput()
            await pause(settle)
            shot("error-key")
            panel.resignKeyFocus()

            panel.debugReset()
            panel.agentError("The shortcut ⌃⌥Space is used by another app. Pick another one in Settings.")
            await pause(settle)
            shot("error-idle")

            panel.debugReset()
            panel.agentTaskStarted("what's the weather in Lisbon this weekend?")
            panel.agentPhaseChanged(.thinking)
            panel.agentSaid("Sunny on Saturday, around 24°C. Sunday turns cloudy in the afternoon, with a chance of light rain in the evening.")
            panel.agentMetrics(TurnMetrics(firstTokenMs: 640, firstActionMs: 1240, turnMs: 3100))
            panel.agentPhaseChanged(.idle)
            await pause(settle)
            shot("finished")

            panel.agentTaskStarted("clean up my desktop")
            panel.agentPhaseChanged(.acting)
            panel.noteStopRequested()
            panel.agentPhaseChanged(.idle)
            await pause(settle)
            shot("stopped")

            // A long conversation: grows to its limit, then scrolls with the newest message visible.
            panel.agentTaskStarted("find the cheapest flight to Lisbon next Friday and show me the options")
            panel.agentPhaseChanged(.thinking)
            panel.agentSaid("Opening Google Flights and searching for flights to Lisbon on Friday.")
            panel.agentSaid("The cheapest is TAP at €142, leaving 07:05 with one stop in Porto.")
            panel.voiceCommitted("only direct flights please")
            panel.agentSaid("Filtering to nonstop flights now.")
            panel.agentSaid("Nonstop options: easyJet €168 at 09:40, TAP €189 at 13:15 and Ryanair €174 at 18:50.")
            panel.agentSaid("The easyJet flight is the cheapest nonstop. Its fare includes one small bag only.")
            panel.agentSaid("I left the results open in Safari, sorted by price.")
            panel.agentPhaseChanged(.idle)
            panel.focusInput()
            await pause(settle)
            shot("conversation")

            panel.debugReset()
            panel.resignKeyFocus()
            panel.agentTaskStarted("open Messages and tell Alex I'll be there at 6")
            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Click #12 “Send”")
            await pause(0.3)
            panel.debugSetHovered(true)
            await pause(settle)
            shot("hover")
            panel.debugSetHovered(false)

            panel.debugReset()
            panel.resignKeyFocus()
            await pause(settle)
            panel.debugSetAnchor(.leading)
            await pause(settle)
            shot("anchored-leading")
            panel.debugSetAnchor(.trailing)
            await pause(settle)
            shot("anchored-trailing")
            panel.debugReset()
            panel.hide()
            await pause(0.3)

            // A note and a circle as the overlay draws them, rendered offscreen (nothing goes on screen).
            let note = ResolvedAnnotation(kind: .note, rect: CGRect(x: 420, y: 300, width: 120, height: 36), points: [],
                                          label: "This is the Send button. Click it when you're ready, or ask me to send it for you.",
                                          color: nil)
            let circle = ResolvedAnnotation(kind: .circle, rect: CGRect(x: 420, y: 300, width: 120, height: 36), points: [],
                                            label: nil, color: nil)
            save("overlay-note-\(appearanceName)") { url in
                OverlayDrawing.debugRender([note, circle], over: appearanceName == "dark" ? .darkGray : .lightGray, to: url)
            }
        }
        NSApp.appearance = nil

        let suite = "app.freefall.snapshot"
        guard let defaults = UserDefaults(suiteName: suite) else { exit(1) }
        defaults.removePersistentDomain(forName: suite)
        let scratch = AppSettings(defaults: defaults)
        let status: () async -> ClaudeStatus = { [settings] in await ClaudeCLI.status(override: settings.claudePath) }
        let cases: [(name: String, model: String, onboarding: Bool)] = [
            ("settings", "openrouter/deepseek/deepseek-v4.1-flash", false),
            ("settings-custom", "custom-openai/", false),
            ("settings-local", "lmstudio/", false),
            ("settings-claude", "haiku", false),
            ("settings-opencode", "opencode/deepseek-v4.1-flash-free", false),
            ("onboarding", "kimi/kimi-k2.7-code-highspeed", true),
        ]
        for item in cases {
            scratch.model = item.model
            // The command bar's menu for this state (providers with a key in the environment are listed).
            let menu = scratch.modelMenuSections(keys: apiKeys)
                .map { "\($0.title) [\($0.choices.map(\.menuTitle).joined(separator: ", "))]" }
            print("\(item.name) menu: " + menu.joined(separator: " | ") + "; pill: \(ModelChoice.named(scratch.model).name)")
            if item.onboarding {
                let window = OnboardingWindowController(settings: scratch, claudeStatus: status,
                                                        permissions: permissions, hotKeyName: scratch.hotKey.displayName)
                window.show()
                await pause(1.2)
                save(item.name) { window.debugSnapshot(to: $0) }
            } else {
                let window = SettingsWindowController(settings: scratch, claudeStatus: status, permissions: permissions,
                                                      autosavesFrame: false)
                window.show()
                await pause(1.2)
                save(item.name) { window.debugSnapshot(to: $0) }
                window.close()
            }
        }
        defaults.removePersistentDomain(forName: suite)
        exit(0)
    }

    /// `Freefall --dump-screen`: print what the model would see for the frontmost app, then quit.
    private func dumpScreenAndExit() {
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let text = await perception.debugDump()
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            exit(0)
        }
    }
}

// MARK: - PanelDelegate

extension AppDelegate: PanelDelegate {
    func panelSubmitted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitToAgent(trimmed, source: .typed)
    }

    func panelRequestedStop() {
        stopTask()
    }

    func panelToggledVoice() {
        toggleVoice()
    }

    func panelRequestedNewConversation() {
        newConversation()
    }

    func panelRequestedSettings() {
        settingsWindow.show()
    }

    func panelSelectedModel(_ modelID: String) {
        settings.model = modelID
        panel.setModel(modelID)
    }
}

// MARK: - AgentUI fan-out

/// Forwards the agent's UI calls to the panel, speaks replies when enabled, and lets the
/// app react to new tasks.
@MainActor
/// Append-only activity log (~/Library/Application Support/Freefall/activity.log): every task,
/// step note, reply and error the agent produces, timestamped. The panel shows the moment; this
/// keeps the record, so "it did nothing" can be answered from the file instead of guesswork.
/// Capped at 1 MB: when it would pass the cap it rotates to activity.log.1 and starts fresh.
enum ActivityLog {
    static let maxBytes = 1_000_000

    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Freefall/activity.log")
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func append(_ text: String) {
        let line = "\(stamp.string(from: Date()))  \(text)\n"
        let url = url
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data(line.utf8)
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
           size + data.count > maxBytes {
            let old = directory.appendingPathComponent("activity.log.1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func open() {
        if !FileManager.default.fileExists(atPath: url.path) { append("activity log started") }
        NSWorkspace.shared.open(url)
    }
}

final class AgentUIFanout: AgentUI {
    private let panel: CommandPanelController
    private let speaker: ReplySpeaker
    private let speech: SpeechListening
    private let soundCues: SoundCues
    var onTaskStarted: (() -> Void)?
    /// App-layer observers (model-routing evidence).
    var onTaskFinished: ((_ successfully: Bool) -> Void)?
    var onMetrics: ((_ metrics: TurnMetrics) -> Void)?

    init(panel: CommandPanelController, speaker: ReplySpeaker, speech: SpeechListening, soundCues: SoundCues) {
        self.panel = panel
        self.speaker = speaker
        self.speech = speech
        self.soundCues = soundCues
    }

    func agentPhaseChanged(_ phase: AgentPhase) { panel.agentPhaseChanged(phase) }
    func agentActivity(_ text: String?) {
        panel.agentActivity(text)
        if let text {
            ActivityLog.append("step: \(text)")
            soundCues.tick()
        }
    }

    func agentSaid(_ text: String) {
        ActivityLog.append("said: \(text)")
        panel.agentSaid(text)
        // Don't talk over the microphone: the recognizer would transcribe our own voice.
        if !speech.isListening { speaker.speak(text) }
    }

    func agentError(_ text: String) {
        ActivityLog.append("error: \(text)")
        panel.agentError(text)
    }
    func agentConfirm(_ question: String) async -> Bool { await panel.agentConfirm(question) }
    func agentMetrics(_ metrics: TurnMetrics) {
        ActivityLog.append("turn: firstToken=\(metrics.firstTokenMs.map { "\($0)ms" } ?? "?") firstAction=\(metrics.firstActionMs.map { "\($0)ms" } ?? "?") turn=\(metrics.turnMs.map { "\($0)ms" } ?? "?")")
        onMetrics?(metrics)
        panel.agentMetrics(metrics)
    }

    func agentTaskStarted(_ instruction: String) {
        ActivityLog.append("task: \(instruction)")
        speaker.stop()
        onTaskStarted?()
        panel.agentTaskStarted(instruction)
    }

    func agentTaskFinished(successfully: Bool) {
        // Only a completed task teaches the playbook: steps from a failed or stopped
        // task are flailing, however cleanly they executed.
        if successfully { PlaybookStore.shared.commitPending() } else { PlaybookStore.shared.discardPending() }
        soundCues.finish(successfully: successfully)
        onTaskFinished?(successfully)
    }
}
