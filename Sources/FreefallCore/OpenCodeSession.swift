import Foundation

/// The model backend for OpenCode (opencode.ai): runs `opencode serve` in the background
/// (`OpenCodeServerProcess`) and talks to it over its local HTTP API. A drop-in replacement for
/// `ClaudeSession`, with the same contract as `HTTPModelSession`:
/// - every `send` produces exactly one `.result`, in order, even on failure;
/// - a `send` while a turn is running is queued and runs after it;
/// - `interrupt()` aborts the running turn, which then reports `.result(subtype: "interrupted")`;
/// - `restart` / `shutdown` drop everything silently;
/// - every tool permission request (`permission.asked`) is rejected; the agent's only tool, `read`, never
///   runs (see `OpenCodeCLI.agentPermissions` for why it is offered at all).
///
/// OpenCode keeps the conversation (one OpenCode session per Freefall conversation). The configuration is
/// an `HTTPModelConfig` of the `.opencode` preset: its `model` is an OpenCode model id, its system prompt
/// and example exchange become the "freefall" agent's prompt (a changed prompt relaunches the server).
/// OpenCode's own retries are not waited for: a turn that OpenCode starts retrying (rate limit, the free
/// tier's limit, a server error) fails at once with OpenCode's message.
@MainActor
public final class OpenCodeSession: ClaudeSessioning {
    public var eventHandler: ((ClaudeEvent) -> Void)?
    /// Never called: a server that exits fails the running turn and is relaunched by the next one.
    public var terminationHandler: ((String?) -> Void)?
    public private(set) var isRunning = false

    private let configProvider: @MainActor () -> HTTPModelConfig?
    /// Whether this session owns the shared `server.pid` file (so a crash's leftover is stopped
    /// at launch). Helper sessions pass false: they must not kill the app's own server.
    private let sharesServerFile: Bool
    private let urlSession: URLSession
    private let streamSession: URLSession

    private var server: OpenCodeServerProcess?
    private var launchTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var sessionID: String?
    /// The model the v2 session was created with / last switched to (2.x keeps the model on
    /// the session, unlike 1.x prompts); nil until a v2 session exists.
    private var lastSentModelRef: String?
    private var generation: UInt64 = 0

    private var queue: [QueuedTurn] = []
    private var active: ActiveTurn?
    private var nextTurnID: UInt64 = 0
    private var outbox: [ClaudeEvent] = []
    private var isFlushing = false
    private var flushScheduled = false

    private struct QueuedTurn {
        let id: UInt64
        let text: String
        let imageJPEG: Data?
    }

    private final class ActiveTurn {
        let id: UInt64
        let config: HTTPModelConfig
        var reader: any OpenCodeReading
        let startedAt = ContinuousClock.now
        var promptTask: Task<Void, Never>?
        var sawBusy = false
        var messageStarted = false
        var text = ""
        var input: Int?
        var output: Int?
        var cacheRead: Int?
        var finish: String?
        /// Tools the model tried to call this turn (each one rejected).
        var rejectedTools: [String] = []

        init(id: UInt64, config: HTTPModelConfig, reader: any OpenCodeReading) {
            self.id = id
            self.config = config
            self.reader = reader
        }

        var durationMs: Int { HTTPModelSession.milliseconds(startedAt.duration(to: .now)) }
    }

    public init(configProvider: @escaping @MainActor () -> HTTPModelConfig?, sharesServerFile: Bool = true) {
        self.configProvider = configProvider
        self.sharesServerFile = sharesServerFile
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: configuration)
        let streaming = URLSessionConfiguration.ephemeral
        streaming.urlCache = nil
        streaming.httpCookieStorage = nil
        streaming.urlCredentialStorage = nil
        streaming.timeoutIntervalForRequest = 60 // The server sends a heartbeat every 10 s.
        streaming.timeoutIntervalForResource = 7 * 24 * 3600
        streamSession = URLSession(configuration: streaming)
    }

    deinit {
        server?.stop()
    }

    // MARK: ClaudeSessioning

    public func start() throws {
        guard !isRunning else { return }
        _ = try validConfig()
        isRunning = true
        launchIfNeeded()
    }

    public func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        try start()
        nextTurnID += 1
        queue.append(QueuedTurn(id: nextTurnID, text: text, imageJPEG: imageJPEG))
        if priority == .now, active != nil {
            interrupt()
        } else {
            startNextTurnIfIdle()
        }
    }

    public func interrupt() {
        guard let turn = active else { return }
        active = nil
        turn.promptTask?.cancel()
        abortOpenCodeSession()
        var events: [ClaudeEvent] = []
        if turn.messageStarted { events.append(.messageStop) }
        events.append(.result(TurnResult(isError: false, subtype: "interrupted", text: turn.text.isEmpty ? nil : turn.text,
                                         durationMs: turn.durationMs, inputTokens: turn.input, outputTokens: turn.output,
                                         cacheReadTokens: turn.cacheRead, terminalReason: "interrupted")))
        deliverLater(events)
        startNextTurnIfIdle()
    }

    /// Drops the conversation and continues in a new OpenCode session (relaunching the server if the
    /// prompt changed). The `ClaudeLaunchConfig` argument is ignored.
    public func restart(config: ClaudeLaunchConfig?) throws {
        dropTurns()
        do {
            _ = try validConfig()
        } catch {
            isRunning = false
            throw error
        }
        isRunning = true
        sessionID = nil
        if let server, server.isRunning, server.agentPrompt == currentAgentPrompt() {
            createSession(generation: generation, server: server)
        } else {
            stopServer()
            launchIfNeeded()
        }
    }

    public func shutdown() {
        dropTurns()
        stopServer()
        isRunning = false
    }

    /// Starts the server ahead of the first task (it takes about a second, and OpenCode's first step pays
    /// for loading its model catalog).
    public func warmUp() {
        guard isRunning || (try? validConfig()) != nil else { return }
        isRunning = true
        launchIfNeeded()
    }

    // MARK: Server

    private func validConfig() throws -> HTTPModelConfig {
        guard let config = configProvider() else { throw HTTPModelSessionError.notConfigured }
        if config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw HTTPModelSessionError.missingModel(provider: "OpenCode")
        }
        return config
    }

    private func currentAgentPrompt() -> String {
        guard let config = configProvider() else { return "" }
        return OpenCodeCLI.agentPrompt(systemPrompt: config.systemPrompt, exampleUser: config.exampleUser,
                                       exampleReply: config.exampleReply)
    }

    private func launchIfNeeded() {
        guard launchTask == nil, server == nil || server?.isRunning == false else { return }
        generation += 1
        let gen = generation
        let prompt = currentAgentPrompt()
        let owner = WeakOwner(self)
        launchTask = Task { [weak self] in
            do {
                guard let executable = await OpenCodeCLI.resolve() else { throw OpenCodeError.notInstalled }
                // 2.x speaks the HttpApi under /api; 1.x the classic routes. An unknown
                // version counts as 1.x: a wrong guess fails the first request loudly.
                let major = await OpenCodeCLI.majorVersion(of: executable) ?? 1
                let server = try await OpenCodeServerProcess.launch(executable: executable, majorVersion: major,
                                                                    agentPrompt: prompt, sharedPidFile: self?.sharesServerFile ?? true) { detail in
                    Task { @MainActor in owner.value?.serverExited(generation: gen, detail: detail) }
                }
                guard let self, self.generation == gen else {
                    server.stop()
                    return
                }
                self.launchTask = nil
                self.server = server
                self.startEventStream(server: server, generation: gen)
                self.createSession(generation: gen, server: server)
            } catch {
                guard let self, self.generation == gen else { return }
                self.launchTask = nil
                // Not running: the next send()/start() relaunches, instead of queueing a turn
                // behind a server that will never exist (which hung the panel in "thinking").
                self.isRunning = false
                self.failQueued(message: (error as? LocalizedError)?.errorDescription ?? "OpenCode didn't start.")
            }
        }
    }

    private func createSession(generation gen: UInt64, server: OpenCodeServerProcess) {
        Task { [weak self] in
            do {
                let created: [String: Any]?
                if server.majorVersion >= 2 {
                    // 2.x: agent and model belong to the session, responses wrap in "data".
                    // The ruleset denies every tool except read, which must ask (and is
                    // rejected by rejectPermission), so no tool ever runs.
                    let ref = OpenCodeCLI.split(model: ((try? self?.validConfig().model) ?? nil) ?? "")
                    created = try await self?.post(server, path: "/api/session", body: [
                        "title": "Freefall",
                        "agent": OpenCodeCLI.agentName,
                        "model": ["id": ref.modelID, "providerID": ref.providerID],
                        "permissions": [
                            ["action": "*", "resource": "*", "effect": "deny"] as [String: Any],
                            ["action": "read", "resource": "*", "effect": "ask"] as [String: Any],
                        ],
                    ])
                } else {
                    created = try await self?.post(server, path: "/session", body: ["title": "Freefall"])
                }
                guard let self, self.generation == gen else { return }
                let wrapped = created?["data"] as? [String: Any]
                guard let id = (wrapped?["id"] as? String) ?? (created?["id"] as? String) else { throw OpenCodeError.failed("OpenCode didn't create a session.") }
                if server.majorVersion >= 2, let createdModel = try? self.validConfig().model {
                    self.lastSentModelRef = createdModel
                }
                self.sessionID = id
                self.deliverLater([.initialized(sessionID: id, model: (try? self.validConfig().model) ?? "")])
                self.startNextTurnIfIdle()
            } catch {
                guard let self, self.generation == gen else { return }
                self.stopServer()
                self.isRunning = false
                self.failQueued(message: "OpenCode: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }
    }

    private func stopServer() {
        generation += 1
        launchTask?.cancel()
        launchTask = nil
        eventTask?.cancel()
        eventTask = nil
        server?.stop()
        server = nil
        sessionID = nil
        lastSentModelRef = nil
    }

    private func serverExited(generation gen: UInt64, detail: String) {
        guard generation == gen else { return }
        let last = detail.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        stopServer()
        if let turn = active {
            fail(turn, message: "OpenCode stopped unexpectedly\(last.isEmpty ? "" : ": \(last)").")
        }
        // Queued turns still need a server: relaunch, or they would wait forever.
        if !queue.isEmpty { launchIfNeeded() }
        flushOutbox()
    }

    // MARK: Events

    private func startEventStream(server: OpenCodeServerProcess, generation gen: UInt64) {
        eventTask?.cancel()
        var request = URLRequest(url: server.url.appendingPathComponent(server.majorVersion >= 2 ? "api/event" : "event"))
        request.setValue(server.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let session = streamSession
        eventTask = Task { [weak self] in
            do {
                let (bytes, _) = try await session.bytes(for: request)
                for try await line in bytes.lines {
                    guard let self, self.generation == gen else { return }
                    self.receive(line: line)
                }
            } catch {}
            guard let self, self.generation == gen, !Task.isCancelled else { return }
            // The stream ended while the server should be up: the running turn can't finish.
            if let turn = self.active {
                // OpenCode's run may go on without us; stop it, so a tool request nobody sees can't keep the
                // session busy for the next task.
                self.abortOpenCodeSession(server: server, sessionID: turn.reader.sessionID)
                self.fail(turn, message: "Lost the connection to OpenCode.")
            }
            self.flushOutbox()
            if server.isRunning { self.startEventStream(server: server, generation: gen) }
        }
    }

    private static func makeReader(sessionID: String, majorVersion: Int) -> any OpenCodeReading {
        majorVersion >= 2
            ? OpenCodeV2TurnReader(sessionID: sessionID)
            : OpenCodeTurnReader(sessionID: sessionID)
    }

    private func receive(line: String) {
        guard let turn = active else {
            // A tool request after its turn ended (failed, interrupted): reject it anyway, or OpenCode's session
            // waits for an answer forever and later prompts queue behind it.
            if let sessionID, line.contains("permission") {
                var reader: any OpenCodeReading = Self.makeReader(sessionID: sessionID, majorVersion: server?.majorVersion ?? 1)
                for case let .permissionAsked(requestID, _) in reader.read(line: line) {
                    rejectPermission(requestID, sessionID: sessionID, withMessage: false)
                }
            }
            return
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["FREEFALL_OPENCODE_DEBUG"] != nil,
           line.contains("permission.asked") || (line.contains("\"tool\"") && line.contains("\"input\"")) {
            FileHandle.standardError.write(Data("[opencode] event: \(line.prefix(700))\n".utf8))
        }
        #endif
        if line.contains("\"session.status\""), line.contains("\"busy\""), line.contains(turn.reader.sessionID) {
            turn.sawBusy = true
        }
        if line.contains("\"session.execution.started\""), line.contains(turn.reader.sessionID) {
            turn.sawBusy = true
        }
        for signal in turn.reader.read(line: line) {
            guard active === turn else { break }
            switch signal {
            case let .text(text):
                if !turn.messageStarted {
                    turn.messageStarted = true
                    outbox.append(.messageStart)
                }
                turn.text += text
                outbox.append(.textDelta(text))
            case let .usage(input, output, cacheRead, finish):
                turn.input = input ?? turn.input
                turn.output = output ?? turn.output
                turn.cacheRead = cacheRead ?? turn.cacheRead
                turn.finish = finish ?? turn.finish
            case .idle:
                // An idle from the run before this one (an aborted turn) arrives before this turn's "busy".
                if turn.sawBusy { complete(turn) }
            case let .permissionAsked(requestID, permission):
                turn.rejectedTools.append(permission)
                // The first rejection carries a message, which lets the model answer with commands in the same
                // turn; later ones don't, which ends OpenCode's loop instead of letting it call tools forever.
                rejectPermission(requestID, sessionID: turn.reader.sessionID, withMessage: turn.rejectedTools.count == 1)
            case let .failed(message), let .retrying(message):
                #if DEBUG
                if ProcessInfo.processInfo.environment["FREEFALL_OPENCODE_DEBUG"] != nil {
                    FileHandle.standardError.write(Data("[opencode] \(signal): \(message)\n".utf8))
                }
                #endif
                abortOpenCodeSession()
                fail(turn, message: Self.userMessage(message))
            }
        }
        flushOutbox()
    }

    // MARK: Turns

    private func startNextTurnIfIdle() {
        while active == nil, isRunning, let server, server.isRunning, let sessionID, !queue.isEmpty {
            let next = queue.removeFirst()
            let config: HTTPModelConfig
            do {
                config = try validConfig()
            } catch {
                deliverLater(failureEvents(message: (error as? LocalizedError)?.errorDescription ?? "Check the model in Freefall Settings.", durationMs: 0))
                continue
            }
            if server.agentPrompt != currentAgentPrompt() {
                // Custom instructions changed: relaunch with the new prompt, then run this turn.
                queue.insert(next, at: 0)
                stopServer()
                launchIfNeeded()
                return
            }
            begin(next, config: config, server: server, sessionID: sessionID)
        }
    }

    private func begin(_ next: QueuedTurn, config: HTTPModelConfig, server: OpenCodeServerProcess, sessionID: String) {
        let turn = ActiveTurn(id: next.id, config: config,
                              reader: Self.makeReader(sessionID: sessionID, majorVersion: server.majorVersion))
        active = turn
        var parts: [[String: Any]] = []
        if let image = next.imageJPEG, config.sendsImages {
            parts.append(["type": "file", "mime": "image/jpeg", "filename": "screen.jpg",
                          "url": "data:image/jpeg;base64," + image.base64EncodedString()])
        }
        parts.append(["type": "text", "text": next.text])
        let model = OpenCodeCLI.split(model: config.model)
        let body: [String: Any] = [
            "agent": OpenCodeCLI.agentName,
            "model": ["providerID": model.providerID, "modelID": model.modelID],
            "parts": parts,
        ]
        turn.promptTask = Task { [weak self] in
            do {
                if server.majorVersion >= 2 {
                    // 2.x: the model sits on the session (switch it if it changed); the
                    // text and any screenshot ride in one prompt body.
                    if self?.lastSentModelRef != config.model {
                        _ = try await self?.post(server, path: "/api/session/\(sessionID)/model",
                                                 body: ["model": ["id": model.modelID, "providerID": model.providerID]])
                        self?.lastSentModelRef = config.model
                    }
                    var promptBody: [String: Any] = ["text": next.text]
                    if let image = next.imageJPEG, config.sendsImages {
                        promptBody["files"] = [["uri": "data:image/jpeg;base64," + image.base64EncodedString()]]
                    }
                    _ = try await self?.post(server, path: "/api/session/\(sessionID)/prompt", body: promptBody)
                } else {
                    _ = try await self?.post(server, path: "/session/\(sessionID)/prompt_async", body: body)
                }
            } catch {
                guard let self, self.active === turn, !Task.isCancelled else { return }
                self.fail(turn, message: "OpenCode didn't accept the message: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
                self.flushOutbox()
            }
        }
    }

    private func complete(_ turn: ActiveTurn) {
        if turn.text.isEmpty, let tool = turn.rejectedTools.first {
            // The model called a tool instead of writing commands. This line can't parse as a command, so the
            // agent loop reports it and asks for commands, instead of the task ending on an "empty reply".
            turn.text = Self.toolCallPlaceholder(tool)
        }
        guard !turn.text.isEmpty else {
            fail(turn, message: "OpenCode returned an empty reply from \(turn.config.model). Try again, or pick another model in Freefall Settings.")
            return
        }
        active = nil
        #if DEBUG
        if ProcessInfo.processInfo.environment["FREEFALL_OPENCODE_DEBUG"] != nil {
            FileHandle.standardError.write(Data("[opencode] reply (tools tried: \(turn.rejectedTools)): \(turn.text.debugDescription)\n".utf8))
        }
        #endif
        let cutOffMidLine = turn.finish == "length" && !turn.text.hasSuffix("\n")
        if turn.messageStarted, !cutOffMidLine { outbox.append(.messageStop) }
        outbox.append(.assistant(text: turn.text, synthetic: false))
        outbox.append(.result(TurnResult(isError: false, subtype: "success", text: turn.text, durationMs: turn.durationMs,
                                         inputTokens: turn.input, outputTokens: turn.output, cacheReadTokens: turn.cacheRead,
                                         terminalReason: cutOffMidLine ? TurnResult.outputLimitReason : "completed")))
        startNextTurnIfIdle()
    }

    private func fail(_ turn: ActiveTurn, message: String) {
        guard active === turn else { return }
        active = nil
        turn.promptTask?.cancel()
        openCodeLog.error("Turn failed (\(turn.config.model, privacy: .public)): \(message, privacy: .public)")
        outbox.append(contentsOf: failureEvents(message: message, durationMs: turn.durationMs))
        startNextTurnIfIdle()
    }

    private func failQueued(message: String) {
        let failed = queue
        queue.removeAll()
        if let turn = active { fail(turn, message: message) }
        for _ in failed { outbox.append(contentsOf: failureEvents(message: message, durationMs: 0)) }
        flushOutboxLater()
    }

    private func failureEvents(message: String, durationMs: Int) -> [ClaudeEvent] {
        [.assistant(text: message, synthetic: true),
         .result(TurnResult(isError: true, subtype: "error", text: message, durationMs: durationMs,
                            terminalReason: TurnResult.modelAPIErrorReason))]
    }

    /// OpenCode's message as the user sees it, naming OpenCode.
    nonisolated static func userMessage(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.contains("free usage") || lowered.contains("free limit") || lowered.contains("free tier") {
            return "OpenCode's free usage limit is reached for now. Try again later, pick another provider in Freefall Settings, or subscribe to OpenCode Go."
        }
        if lowered.contains("opencode") { return trimmed }
        return "OpenCode: \(trimmed.isEmpty ? "the request failed." : trimmed)"
    }

    /// The reply text for a turn in which the model only called a tool. It starts with "#", so the command
    /// parser reports it as invalid and the agent loop asks the model for commands (a line starting with a
    /// letter would pass as prose and end the task with it shown to the user).
    nonisolated static func toolCallPlaceholder(_ tool: String) -> String {
        "#tool-call \(tool): no tools exist here; write Freefall commands as plain lines\n"
    }

    /// Answers a tool's permission request with "reject" (the tool never runs). Falls back to the older
    /// endpoint; a request either endpoint no longer knows (404) was already answered, e.g. by an earlier
    /// reject, which also rejects the session's other pending requests, or by an abort. Only another failure
    /// aborts the run, of the session that asked; an unanswered request never runs the tool either.
    private func rejectPermission(_ requestID: String, sessionID: String, withMessage: Bool) {
        guard let server else { return }
        openCodeLog.info("Rejecting an OpenCode tool permission request")
        if server.majorVersion >= 2 {
            // 2.x: one reply endpoint, "decision" instead of "reply".
            var reply: [String: Any] = ["decision": "reject"]
            if withMessage { reply["message"] = Self.toolRejection }
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.post(server, path: "/api/session/\(sessionID)/permission/\(requestID)/reply", body: reply)
                } catch where Self.isNotFound(error) {
                    return
                } catch {
                    openCodeLog.error("Couldn't reject a tool permission request; aborting the run")
                    self.abortOpenCodeSession(server: server, sessionID: sessionID)
                }
            }
            return
        }
        var body: [String: Any] = ["reply": "reject"]
        // With a message, OpenCode hands the rejection back to the model in the same turn, so it can still
        // answer with commands (instead of the turn ending with no reply).
        if withMessage { body["message"] = Self.toolRejection }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.post(server, path: "/permission/\(requestID)/reply", body: body)
            } catch where Self.isNotFound(error) {
                return
            } catch {
                do {
                    _ = try await self.post(server, path: "/session/\(sessionID)/permissions/\(requestID)", body: ["response": "reject"])
                } catch where Self.isNotFound(error) {
                    return
                } catch {
                    openCodeLog.error("Couldn't reject a tool permission request; aborting the run")
                    self.abortOpenCodeSession(server: server, sessionID: sessionID)
                }
            }
        }
    }

    nonisolated private static func isNotFound(_ error: Error) -> Bool {
        if case let OpenCodeError.failed(message) = error { return message.hasPrefix("HTTP 404") }
        return false
    }

    static let toolRejection = "No tools are available. Reply only with Freefall commands, one per line, as plain text."

    private func abortOpenCodeSession() {
        guard let server, let sessionID else { return }
        abortOpenCodeSession(server: server, sessionID: sessionID)
    }

    private func abortOpenCodeSession(server: OpenCodeServerProcess, sessionID: String) {
        let path = server.majorVersion >= 2 ? "/api/session/\(sessionID)/interrupt" : "/session/\(sessionID)/abort"
        Task { [weak self] in _ = try? await self?.post(server, path: path, body: [:]) }
    }

    private func dropTurns() {
        if active != nil { abortOpenCodeSession() }
        active?.promptTask?.cancel()
        active = nil
        queue.removeAll()
        outbox.removeAll()
    }

    // MARK: HTTP

    private func post(_ server: OpenCodeServerProcess, path: String, body: [String: Any]) async throws -> [String: Any]? {
        var request = URLRequest(url: URL(string: server.url.absoluteString + path)!)
        request.httpMethod = "POST"
        request.setValue(server.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await urlSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            throw OpenCodeError.failed("HTTP \(status)\(text.isEmpty ? "" : ": \(text)")")
        }
        guard !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Event delivery

    private func deliverLater(_ events: [ClaudeEvent]) {
        outbox.append(contentsOf: events)
        flushOutboxLater()
    }

    private func flushOutboxLater() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            self.flushOutbox()
        }
    }

    private func flushOutbox() {
        guard !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        while !outbox.isEmpty {
            eventHandler?(outbox.removeFirst())
        }
    }

    /// A weak reference that can cross into the server's exit handler.
    private final class WeakOwner: @unchecked Sendable {
        weak var value: OpenCodeSession?
        init(_ value: OpenCodeSession) { self.value = value }
    }

    // MARK: Settings helpers

    /// Runs one tiny turn through OpenCode and reports whether it worked and how fast (Settings' Test
    /// button). Starts its own server, which it stops afterwards.
    public static func testConnection(_ config: HTTPModelConfig) async -> ModelConnectionTest {
        var probe = config
        probe.systemPrompt = "Reply with exactly the word: done"
        probe.exampleUser = ""
        probe.exampleReply = ""
        let session = OpenCodeSession(configProvider: { probe }, sharesServerFile: false)
        let started = ContinuousClock.now
        var firstToken: Int?
        let result: TurnResult? = await withCheckedContinuation { continuation in
            var resumed = false
            func finish(_ value: TurnResult?) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            session.eventHandler = { event in
                switch event {
                case .textDelta where firstToken == nil:
                    firstToken = HTTPModelSession.milliseconds(started.duration(to: .now))
                case let .result(result):
                    finish(result)
                default:
                    break
                }
            }
            do {
                try session.send(text: "Say done.", imageJPEG: nil, priority: nil)
            } catch {
                finish(TurnResult(isError: true, subtype: "error", text: (error as? LocalizedError)?.errorDescription))
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(60))
                finish(TurnResult(isError: true, subtype: "error", text: "OpenCode didn't answer within 60 seconds."))
            }
        }
        session.shutdown()
        let total = HTTPModelSession.milliseconds(started.duration(to: .now))
        guard let result, !result.isError else {
            return ModelConnectionTest(ok: false, firstTokenMs: firstToken, totalMs: total,
                                       message: result?.text ?? "OpenCode didn't answer.")
        }
        let seconds = String(format: "%.1f", Double(firstToken ?? total) / 1000)
        return ModelConnectionTest(ok: true, firstTokenMs: firstToken, totalMs: total,
                                   message: "Works: first reply after \(seconds) s (includes starting OpenCode).")
    }
}
