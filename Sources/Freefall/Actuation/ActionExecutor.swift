import AppKit
import ApplicationServices
import FreefallCore
import os

/// Runs the model's actions strictly in order on a single worker task.
///
/// - `enqueue` returns immediately; a worker starts when the queue was idle.
/// - `drain()` waits until the queue is empty and nothing is in flight (any number of callers).
/// - `cancelAll()` drops the queue, cancels the in-flight action (input loops stop at their next
///   step, without leaving keys or buttons pressed) and resumes all drainers.
/// - While `isPaused`, the worker waits before starting the next action.
///
/// Failures (unresolvable elements, unknown keys, failed `open`) are reported to the delegate and
/// as feedback. A failure of a command that touches the UI, or a declined confirmation (explicit
/// `confirm`, typing into a password field, a guarded shortcut such as ⌘Q, or opening a file or
/// non-web URL), drops the rest of the queue, and later actions are dropped too until the agent loop
/// has read the feedback (`takeFeedback`) or called `cancelAll` (see `BatchDrop`): the rest of the
/// batch was planned on that command, and commands the model is still streaming can't run past the
/// user's "no".
///
/// Approvals are scoped: an approved `confirm` covers password checks in the next action only, and
/// only when it mentions a password (`PasswordCheck`); a password approval covers that field only;
/// guarded shortcuts and risky `open`s always ask with their own executor-written prompt, unless that
/// same prompt was the last one approved.
///
/// Freefall's own windows are invisible to perception, so input acts as if they weren't there:
/// the command panel gives up keyboard focus before keys are posted, and its windows let mouse
/// events through at a pointer target (see `ActuationWindows`).
@MainActor
final class ActionExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?
    /// Learned-playbook hook: (bundleID, command, succeeded, error) for every UI action.
    var onOutcome: ((_ bundleID: String, _ command: String, _ succeeded: Bool, _ error: String?) -> Void)?
    private var lastAnnouncedDescription: String?
    /// Screen point of the last bare point click, awaiting focus verification before keys
    /// are posted (see verifyPointClickFocus). Nil after any element click or other action.
    private var pendingPointClick: CGPoint?

    var isPaused = false {
        didSet {
            if !isPaused { resumePauseWaiters() }
        }
    }

    private let resolver: any ElementResolving
    private let overlay: any OverlayPresenting
    private let settings: AppSettings
    private let input: InputController
    private let launcher: AppLauncher

    private var queue: [Action] = []
    private var worker: Task<Void, Never>?
    /// Bumped by `cancelAll`; a worker or action from an older generation must not report back.
    private var generation = 0
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var feedback: [String] = []
    /// When an explicit `confirm` was approved; the next action that touches the UI takes it.
    private var confirmApprovedAt: TimeInterval?
    /// The approved `confirm` mentioned a password, so it may cover the next action's password checks.
    private var confirmCoversPassword = false
    /// The `confirm` right before the action being performed covers its password checks.
    private var actionIsConfirmed = false
    /// The text of the last approved `confirm`, taken (like `confirmApprovedAt`) by the next action.
    private var approvedConfirmText: String?
    /// The approved `confirm` right before the action being performed, whatever it said: it can cover
    /// the live Return/Space question when it names the same button (`LiveKeyCheck.Question`).
    private var precedingConfirm: String?
    /// Password fields the user approved typing into, each approval for that field only.
    private var approvedPasswordFields: [(element: AXUIElement, uptime: TimeInterval)] = []
    /// The last approved guarded-shortcut or `open` prompt, cleared by any other approval.
    private var lastExactApproval: (prompt: String, uptime: TimeInterval)?
    /// Drops the rest of the batch after a failure or a "no", until `takeFeedback` or `cancelAll`.
    private var batchDrop = BatchDrop()
    /// The app this batch's last `open` brought forward, for the agent loop's done check.
    private(set) var openedAppPID: Int32?
    /// Set when an `open` returned before its app came to the front: keys wait for that app (see
    /// `ensureKeyboardTarget`). It ends when the app is in front, at the next observation, when the
    /// agent loop reads the feedback (`takeFeedback`, the end of a batch or instant run), on
    /// `cancelAll` (a new generation), or after `KeyboardTarget.Hold.lifetime`.
    private var keyboardHold: KeyboardTarget.Hold?

    private static let logger = Logger(subsystem: "app.freefall", category: "executor")
    /// How long an approval stays usable (a `confirm` for the next action, a password approval for
    /// its field, an exact prompt for an identical repeat).
    private static let approvalWindow: TimeInterval = 15
    private static let maxFeedbackItems = 20
    private static let maxWait = 15_000
    private static let passwordPrompt = "Type into a password field?"
    private static let unknownFieldPrompt = "Type into a field that may be a password field?"
    /// Half the side of the square drawn around a point target.
    private static let pointAnnotationRadius: CGFloat = 22

    private static let clickSettle: Duration = .milliseconds(35)
    private static let keySettle: Duration = .milliseconds(15)
    private static let typeSettle: Duration = .milliseconds(10)
    /// After the command panel gives keyboard focus back, before keys are posted.
    private static let focusSettle: Duration = .milliseconds(40)
    /// Around a pointer action whose target was under one of Freefall's windows.
    private static let passThroughSettle: Duration = .milliseconds(15)
    /// Polling for focus to move after a Tab or Return, and the longest wait for it.
    private static let focusPoll: Duration = .milliseconds(15)
    private static let focusMoveTimeout: Duration = .milliseconds(250)
    /// Polling for focus to land after `set` clicks its target or after ⌘L, and the longest wait.
    private static let focusLandPoll: Duration = .milliseconds(25)
    private static let focusLandTimeout: Duration = .milliseconds(250)
    /// Polling for a held app to come to the front before keys are sent, and the longest wait.
    private static let keyboardTargetPoll: Duration = .milliseconds(25)
    private static let keyboardTargetTimeout: Duration = .milliseconds(500)

    init(resolver: any ElementResolving, overlay: any OverlayPresenting, settings: AppSettings,
         input: InputController = InputController(), launcher: AppLauncher = AppLauncher()) {
        self.resolver = resolver
        self.overlay = overlay
        self.settings = settings
        self.input = input
        self.launcher = launcher
        launcher.prewarm()
    }

    // MARK: - ActionExecuting

    func enqueue(_ action: Action) {
        guard !action.isControl else { return }
        if batchDrop.isDropping {
            batchDrop.drop(action)
            Self.logger.info("Dropped \(action.actuationKind, privacy: .public) after a failed or declined command")
            return
        }
        queue.append(action)
        startWorkerIfNeeded()
    }

    func drain() async {
        guard isBusy else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !isBusy {
                    continuation.resume()
                } else {
                    drainWaiters[id] = continuation
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.resumeDrainWaiter(id) }
        }
    }

    func cancelAll() {
        generation &+= 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        batchDrop = BatchDrop()
        confirmApprovedAt = nil
        confirmCoversPassword = false
        actionIsConfirmed = false
        approvedConfirmText = nil
        precedingConfirm = nil
        approvedPasswordFields.removeAll()
        lastExactApproval = nil
        openedAppPID = nil
        resumePauseWaiters() // a paused (now stale) worker wakes up and exits
        resumeDrainWaiters()
    }

    func takeFeedback() -> [String] {
        var items = feedback
        if let note = batchDrop.takeNote() { items.append(note) }
        feedback.removeAll()
        keyboardHold = nil // the batch is over; the next one starts from a fresh look
        openedAppPID = nil
        // A `confirm` covers the next action of its own batch only. One whose action never ran (the line
        // after it was refused before reaching the queue) must not carry into the next turn.
        confirmApprovedAt = nil
        confirmCoversPassword = false
        approvedConfirmText = nil
        precedingConfirm = nil
        return items
    }

    // MARK: - Queue

    private var isBusy: Bool { worker != nil || !queue.isEmpty }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        let generation = generation
        worker = Task { [weak self] in
            await self?.runQueue(generation: generation)
        }
    }

    private func runQueue(generation gen: Int) async {
        while gen == generation, !Task.isCancelled {
            if isPaused {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pauseWaiters.append(continuation)
                }
                continue
            }
            guard !queue.isEmpty else { break }
            let action = queue.removeFirst()
            await perform(action, generation: gen)
        }
        // After cancelAll, the new generation owns `worker` and the drainers were already resumed.
        guard gen == generation else { return }
        worker = nil
        resumeDrainWaiters()
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    private func resumeDrainWaiter(_ id: UUID) {
        drainWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumePauseWaiters() {
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func addFeedback(_ text: String) {
        feedback.append(text)
        if feedback.count > Self.maxFeedbackItems {
            feedback.removeFirst(feedback.count - Self.maxFeedbackItems)
        }
    }

    // MARK: - Performing

    private enum ExecutorError: Error {
        /// Reported to the delegate and fed back to the model.
        case failed(String)
        /// The user said no: feed back and drop the rest of the queue.
        case declined(String)
    }

    /// `verify` found a button or field disabled; `resolveEnabled` gives it a moment before refusing.
    private struct DisabledTarget: Error {
        let message: String
    }

    /// Where an action lands on screen.
    private struct ResolvedTarget {
        var point: CGPoint
        var element: ResolvedElement?
    }

    private func perform(_ action: Action, generation gen: Int) async {
        let started = ContinuousClock.now
        lastAnnouncedDescription = nil
        // The app this action is aimed at, captured before it (or an open) changes the frontmost app.
        let outcomeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // A point click's focus check applies only to the very next keyboard action.
        switch action {
        case .click, .type, .key: break
        default: pendingPointClick = nil
        }
        if action.touchesUI {
            // An approved `confirm` that mentioned a password covers the next action that does
            // something, and only that one.
            let confirmIsFresh = confirmApprovedAt.map {
                ProcessInfo.processInfo.systemUptime - $0 < Self.approvalWindow
            } ?? false
            actionIsConfirmed = confirmCoversPassword && confirmIsFresh
            precedingConfirm = confirmIsFresh ? approvedConfirmText : nil
            confirmApprovedAt = nil
            confirmCoversPassword = false
            approvedConfirmText = nil
        }
        let outcome: String
        var failureMessage: String?
        do {
            try await execute(action, generation: gen)
            outcome = "done"
        } catch ExecutorError.failed(let message) {
            outcome = "failed"
            failureMessage = message
            if gen == generation {
                addFeedback(message)
                if BatchDrop.failureDropsRest(action) {
                    batchDrop.start(.failed(action.shortDescription), dropping: queue)
                    queue.removeAll()
                }
                delegate?.executorDidFail(action, error: message)
                // The message can carry an `open` target (a URL or search text): keep it out of the
                // persisted log.
                Self.logger.error("\(action.actuationKind, privacy: .public) failed: \(message, privacy: .private)")
            }
        } catch ExecutorError.declined(let message) {
            outcome = "declined"
            if gen == generation {
                addFeedback("User declined: \(message)")
                batchDrop.start(.declined, dropping: queue)
                queue.removeAll()
            }
        } catch {
            outcome = "cancelled"
        }
        let elapsed = (ContinuousClock.now - started).actuationMilliseconds
        Self.logger.debug("\(action.actuationKind, privacy: .public) \(outcome, privacy: .public) in \(elapsed, format: .fixed(precision: 1)) ms")
        if action.touchesUI, outcome == "done" || outcome == "failed", let outcomeBundleID,
           let entry = Self.playbookEntry(for: action, description: lastAnnouncedDescription) {
            onOutcome?(outcomeBundleID, entry, outcome == "done", failureMessage)
        }
    }

    /// What a finished action teaches the playbook. Typed/set text is never recorded.
    private static func playbookEntry(for action: Action, description: String?) -> String? {
        switch action {
        case .type(_): return "type text (value withheld)"
        case .set(_, _): return "set field (value withheld)"
        case .click(.point, _, _, _): return nil // raw coordinates teach nothing next time
        case .open(_): return nil // an open belongs to the app it opened, not the one before it
        default: return description ?? action.shortDescription
        }
    }

    private func execute(_ action: Action, generation gen: Int) async throws {
        switch action {
        case let .click(target, button, count, modifiers):
            let mods = modifiers.isEmpty ? "" : " with " + KeyCombo(modifiers: modifiers, key: "").displayName
            announce(action, "\(Self.clickVerb(button: button, count: count)) \(phrase(for: target))\(mods)")
            try await click(resolveEnabled(target), button: button, count: count, modifiers: modifiers)

        case .move(let target):
            announce(action, "Move to \(phrase(for: target))")
            let point = try resolve(target).point
            try await withPointerPassThrough(at: [point]) {
                await glide(to: point)
            }

        case let .drag(from, to):
            announce(action, "Drag \(phrase(for: from)) to \(phrase(for: to))")
            let start = try resolve(from)
            let end = try resolve(to)
            try await withPointerPassThrough(at: [start.point, end.point]) {
                await glide(to: start.point)
                try Task.checkCancellation()
                let duration = max(0.2, settings.mouseSpeed.glideDuration * 1.5)
                overlay.moveAgentCursor(to: end.point, duration: duration)
                await input.drag(from: start.point, to: end.point, duration: duration)
                await settle(Self.clickSettle)
            }

        case let .scroll(target, dx, dy):
            announce(action, Self.scrollDescription(dx: dx, dy: dy) + (target.map { " in \(phrase(for: $0))" } ?? ""))
            let point = try target.map { try resolve($0).point }
            // Without a target the wheel event goes wherever the pointer is, which may be the panel
            // the user just clicked into.
            try await withPointerPassThrough(at: [point ?? input.mouseLocation]) {
                if let point {
                    await glide(to: point)
                    try Task.checkCancellation()
                }
                await input.scroll(at: point, dx: dx, dy: dy)
            }

        case .type(let text):
            await prepareKeyboard()
            try await ensureKeyboardTarget()
            try await verifyPointClickFocus()
            let field = await ActuationAX.focusedField()
            try Task.checkCancellation()
            announce(action, Self.typeDescription(Self.firstPart(of: text), into: field))
            try await checkPasswordField(field, generation: gen)
            try await typeGuarded(text, firstField: field, action: action, generation: gen)

        case let .set(target, text):
            try await set(target, to: text, action: action, generation: gen)

        case .key(let combos):
            announce(action, "Press " + combos.map(\.displayName).joined(separator: " "))
            let unknown = input.unknownKeys(in: combos)
            guard unknown.isEmpty else {
                throw ExecutorError.failed("unknown key " + unknown.map { "\"\($0)\"" }.joined(separator: ", "))
            }
            if let prompt = Self.guardedShortcutPrompt(for: combos) {
                // App-scope guard: before destructive shortcuts (⌘Q/⌘W), verify frontmost app
                // matches the target app. If the user asked to "close Spotify", we should be
                // in Spotify before pressing ⌘Q. Mismatch ⇒ refuse and tell the model.
                if let scopeRefusal = appScopeRefusal(for: combos) {
                    throw ExecutorError.failed(scopeRefusal)
                }
                try await requireExactApproval(prompt, generation: gen)
            }
            await prepareKeyboard()
            try await ensureKeyboardTarget()
            try await verifyPointClickFocus()
            try Task.checkCancellation()
            try await pressCheckingLiveTargets(combos, generation: gen)
            await settle(Self.keySettle)

        case .open(let target):
            announce(action, "Open \(target.truncatedForDisplay(48))")
            // While keys are held for another app, no keys: the page opens through the launcher.
            if let url = AppLauncher.webURL(for: target), activeKeyboardHold() == nil,
               let browser = AppLauncher.frontmostBrowserWithWindow() {
                // Same tab, like typing in the address bar: "open YouTube" then "play a video"
                // must not leave the user with two YouTube tabs.
                if try await openInCurrentTab(url, in: browser) {
                    addFeedback("opened \(url.absoluteString.truncatedForDisplay(80)) in the current \(browser.name) tab")
                    break
                }
                let result = try await launcherResult {
                    try await self.launcher.openWebPage(url, in: browser)
                }
                adoptOpenResult(result, note: "the address bar didn't take focus, so it opened in a new tab",
                                generation: gen)
                break
            }
            let result = try await launcherResult {
                try await self.launcher.open(target) { prompt in
                    try await self.requireExactApproval(prompt, generation: gen)
                }
            }
            adoptOpenResult(result, note: nil, generation: gen)

        case .wait(let milliseconds):
            announce(action, action.shortDescription)
            try await Task.sleep(for: .milliseconds(min(max(milliseconds, 0), Self.maxWait)))

        case .say(let text):
            announce(action, text.truncatedForDisplay(60))
            delegate?.executorDidSay(text)

        case .annotate(let annotation):
            announce(action, action.shortDescription)
            overlay.showAnnotation(try resolveAnnotation(annotation))

        case .clearAnnotations:
            announce(action, action.shortDescription)
            overlay.clearAnnotations()

        case .confirm(let message):
            announce(action, action.shortDescription)
            let frontmost = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
            let question = message
            let approved = await delegate?.executorNeedsConfirmation(message) ?? false
            ActivityLog.append("confirm: question=\"\(question)\" frontmost=\(frontmost) decision=\(approved ? "approved" : "declined")")
            guard gen == generation, !Task.isCancelled else { throw CancellationError() }
            guard approved else { throw ExecutorError.declined(message) }
            confirmApprovedAt = ProcessInfo.processInfo.systemUptime
            confirmCoversPassword = PasswordCheck.confirmCovers(message)
            approvedConfirmText = message
            lastExactApproval = nil

        case .look, .done:
            return // handled by the agent loop
        }
    }

    private func announce(_ action: Action, _ description: String) {
        lastAnnouncedDescription = description
        delegate?.executorWillPerform(action, description: description)
    }

    // MARK: - Pointer actions

    private func click(_ target: ResolvedTarget, button: MouseButton, count: Int, modifiers: [KeyModifier]) async throws {
        try await withPointerPassThrough(at: [target.point]) {
            await glide(to: target.point)
            try Task.checkCancellation()
            overlay.showTargetHalo(at: target.point)

            // Menu items respond reliably to AXPress (no hover/timing issues); fall back to clicking.
            if button == .left, count == 1, modifiers.isEmpty,
               let element = target.element, let axElement = element.axElement,
               element.info.isMenuBarItem || element.info.role == "AXMenuItem" || element.info.role == "AXMenuBarItem" {
                let outcome = await ActuationAX.press(axElement)
                try Task.checkCancellation()
                if outcome == .performed {
                    overlay.showClickRipple(at: target.point)
                    pendingPointClick = nil
                    await settle(Self.clickSettle)
                    return
                }
            }

            await input.click(at: target.point, button: button, count: count, modifiers: modifiers)
            overlay.showClickRipple(at: target.point)
            // Remember a bare point click: the next type/key first verifies that focus
            // landed in a field containing this point (verifyPointClickFocus).
            pendingPointClick = target.element == nil ? target.point : nil
            await settle(Self.clickSettle)
        }
    }

    /// Focuses the target, checks that the focus landed on it, selects all, then types the text
    /// (or deletes when empty). A target that can never take text, or a focus that stays elsewhere
    /// (the click hit a label or padding), is refused before ⌘A, so a document or page around the
    /// field is never selected and replaced.
    private func set(_ target: Target, to text: String, action: Action, generation gen: Int) async throws {
        let info = elementInfo(for: target)
        if case .element(let id) = target, let refusal = SetFocusCheck.preflight(targetRole: info?.role, id: id) {
            throw ExecutorError.failed(refusal)
        }
        let knownSecure = info?.isSecure ?? false
        announce(action, knownSecure
                 ? "Fill password field \(phrase(for: target))"
                 : "Set \(phrase(for: target)) to “\(Self.firstPart(of: text).truncatedForDisplay(32))”")
        let resolved = try await resolveEnabled(target)
        if knownSecure {
            let field = ActuationAX.FocusedField(element: resolved.element?.axElement, role: nil, security: .secure)
            try await checkPasswordField(field, generation: gen)
        }

        let field: ActuationAX.FocusedField
        if !knownSecure, let focused = await focusWithoutClicking(resolved) {
            field = focused
        } else {
            try await withPointerPassThrough(at: [resolved.point]) {
                await glide(to: resolved.point)
                try Task.checkCancellation()
                await input.click(at: resolved.point, button: .left, count: 1, modifiers: [])
                overlay.showClickRipple(at: resolved.point)
                await settle(Self.clickSettle)
            }
            try Task.checkCancellation()
            await prepareKeyboard()
            field = try await focusAfterClick(on: resolved, target: target)
        }
        try Task.checkCancellation()
        try await ensureKeyboardTarget()
        // The element list may not have flagged it (e.g. a coordinate target): check what got focus.
        if !knownSecure { try await checkPasswordField(field, generation: gen) }
        await prepareKeyboard() // a question takes the keyboard
        try Task.checkCancellation()

        await input.press([KeyCombo(modifiers: [.command], key: "a")])
        await settle(Self.keySettle)
        try Task.checkCancellation()
        if text.isEmpty {
            await input.press([KeyCombo(key: "delete")])
            await settle(Self.keySettle)
        } else {
            try await typeGuarded(text, firstField: field, action: action, generation: gen)
        }
    }

    /// The fast way into a native field: ask the app to focus it through accessibility, skipping
    /// the glide and the click. Only for an element of the frontmost app (AX focus doesn't
    /// activate an app, so keys would go elsewhere), and only when reading the focus back shows
    /// the target has it. Nil means "click it instead".
    private func focusWithoutClicking(_ resolved: ResolvedTarget) async -> ActuationAX.FocusedField? {
        guard let element = resolved.element, let axElement = element.axElement,
              element.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        await prepareKeyboard()
        guard !Task.isCancelled, await ActuationAX.setFocused(axElement) else { return nil }
        let field = await ActuationAX.focusedField()
        let relation = await ActuationAX.relation(of: field.element, to: axElement)
        return SetFocusCheck.focusLanded(focusedRole: field.role, relation: relation) ? field : nil
    }

    /// After `set` clicked its target, reads the focus until it lands on the target (see
    /// `SetFocusCheck.decide`) and returns that reading; throws when it never does.
    private func focusAfterClick(on resolved: ResolvedTarget, target: Target) async throws -> ActuationAX.FocusedField {
        let axTarget = resolved.element?.axElement
        let name: String
        switch target {
        case .element(let id): name = "#\(id)"
        case .point(let point): name = Self.pointText(point)
        }
        let deadline = ContinuousClock.now + Self.focusLandTimeout
        while true {
            let deadlinePassed = ContinuousClock.now >= deadline
            let field = await ActuationAX.focusedField()
            try Task.checkCancellation()
            var relation = SetFocusCheck.FocusRelation.unknown
            if let axTarget { relation = await ActuationAX.relation(of: field.element, to: axTarget) }
            switch SetFocusCheck.decide(targetIsElement: axTarget != nil, focusedRole: field.role, relation: relation,
                                        deadlinePassed: deadlinePassed, targetName: name) {
            case .proceed:
                return field
            case .wait:
                await settle(Self.focusLandPoll)
                try Task.checkCancellation()
            case .refuse(let message):
                throw ExecutorError.failed(message)
            }
        }
    }

    /// After a bare point click (no element), the next keyboard action must not type blind:
    /// poll the focused field briefly and refuse when focus sits in a different text field
    /// than the one clicked - the click missed, or focus never left an earlier field (search
    /// boxes in Electron apps). No readable field containing the point (some apps report
    /// none, or a container) proceeds as before after the same short wait.
    private func verifyPointClickFocus() async throws {
        guard let point = pendingPointClick else { return }
        pendingPointClick = nil
        let started = ContinuousClock.now
        let deadline = started + Self.focusLandTimeout
        // When the app reports no readable text field at all, don't wait the full timeout:
        // give focus a moment to appear, then proceed as before.
        let unreadableDeadline = started + Self.focusLandPoll * 2
        var sawReadableField = false
        while true {
            let field = await ActuationAX.focusedField()
            try Task.checkCancellation()
            if let element = field.element, let role = field.role,
               Self.textFieldRoles.contains(role),
               let frame = await ActuationAX.frame(of: element) {
                sawReadableField = true
                if frame.insetBy(dx: -6, dy: -6).contains(point) { return }
                if ContinuousClock.now >= deadline {
                    throw ExecutorError.failed("keys not sent: clicking at \(Int(point.x)),\(Int(point.y)) focused a different field; click the intended field, then type")
                }
            } else if !sawReadableField, ContinuousClock.now >= unreadableDeadline {
                return
            }
            if ContinuousClock.now >= deadline { return }
            await settle(Self.focusLandPoll)
            try Task.checkCancellation()
        }
    }

    private static let textFieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]

    /// Runs a pointer action while Freefall's own windows at `points` let mouse events through.
    /// Perception never shows those windows (the command panel at the top center of the screen),
    /// so the model aims at what is under them; without this the click, scroll or hover would land
    /// on the panel, and a click would also give it keyboard focus.
    private func withPointerPassThrough(at points: [CGPoint], _ body: () async throws -> Void) async throws {
        let windows = ActuationWindows.letMouseThrough(at: points)
        guard !windows.isEmpty else { return try await body() }
        defer { ActuationWindows.restoreMouse(windows) }
        await settle(Self.passThroughSettle) // let the window server apply it before the first event
        try await body()
        await settle(Self.passThroughSettle) // route the last events before the panel takes the mouse back
    }

    /// Glides the real pointer and the overlay's cursor badge together.
    private func glide(to point: CGPoint) async {
        let duration = glideDuration(to: point)
        overlay.moveAgentCursor(to: point, duration: duration)
        await input.moveMouse(to: point, duration: duration)
    }

    /// The configured glide, shortened for short hops (40 % minimum, full length from 600 pt).
    private func glideDuration(to point: CGPoint) -> TimeInterval {
        let base = settings.mouseSpeed.glideDuration
        guard base > 0 else { return 0 }
        let from = input.mouseLocation
        let distance = Double(hypot(point.x - from.x, point.y - from.y))
        guard distance >= 1 else { return 0 }
        return base * min(1, max(0.4, distance / 600))
    }

    /// Short sleep so the target app can keep up; cancellation is noticed by the next check.
    private func settle(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    // MARK: - Keyboard actions

    /// The command panel keeps keyboard focus after the user types an instruction or answers a
    /// question; hand it back to the app being controlled before posting keys.
    private func prepareKeyboard() async {
        if ActuationWindows.resignKeyFocus() { await settle(Self.focusSettle) }
    }

    /// Refuses to post keys when they would go to the wrong app: a system dialog the model hasn't
    /// seen is in front, or an `open` returned before its app came to the front (`keyboardHold`).
    /// In the second case it waits up to 500 ms for that app first. It never activates the app
    /// itself: that could pull focus away from a dialog the app just opened. Costs one frontmost
    /// lookup when nothing is held.
    private func ensureKeyboardTarget() async throws {
        let front = NSWorkspace.shared.frontmostApplication
        let observedBundle = resolver.lastObservation?.bundleID
        if KeyboardTarget.isUnseenSystemPrompt(frontBundle: front?.bundleIdentifier, observedBundle: observedBundle) {
            Self.logger.info("Keys refused: \(front?.bundleIdentifier ?? "?", privacy: .public) is in front, observed \(observedBundle ?? "?", privacy: .public)")
            throw ExecutorError.failed(KeyboardTarget.systemPromptMessage(front: front?.localizedName))
        }
        guard var hold = activeKeyboardHold() else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // After one refusal in this batch, later keys are refused at once instead of waiting again.
        let deadline = ContinuousClock.now + (hold.refused ? .zero : Self.keyboardTargetTimeout)
        while true {
            let front = NSWorkspace.shared.frontmostApplication
            switch KeyboardTarget.verdict(pending: hold.pid, front: front?.processIdentifier, ownPID: ownPID,
                                          deadlinePassed: ContinuousClock.now >= deadline) {
            case .proceed:
                keyboardHold = nil
                return
            case .wait:
                try await Task.sleep(for: Self.keyboardTargetPoll)
            case .refuse:
                hold.refused = true
                keyboardHold = hold
                let expectedBundle = NSRunningApplication(processIdentifier: hold.pid)?.bundleIdentifier
                Self.logger.info("Keys refused: \(front?.bundleIdentifier ?? "?", privacy: .public) is in front, not \(expectedBundle ?? "?", privacy: .public)")
                throw ExecutorError.failed(KeyboardTarget.refusalMessage(front: front?.localizedName, expected: hold.name))
            }
        }
    }

    /// The keyboard hold, unless it has ended (the model looked again, the queue was cancelled, or
    /// it expired).
    private func activeKeyboardHold() -> KeyboardTarget.Hold? {
        guard let hold = keyboardHold else { return nil }
        if hold.isStale(observationStamp: resolver.lastObservation?.timestamp, generation: generation,
                        now: ProcessInfo.processInfo.systemUptime) {
            keyboardHold = nil
            return nil
        }
        return hold
    }

    /// Loads `url` in the frontmost browser's current tab: ⌘L, then the address and Return, but
    /// only once the focus is in the browser's address bar and not in a field of the page. False
    /// when it never got there (nothing was typed).
    private func openInCurrentTab(_ url: URL, in browser: AppLauncher.FrontBrowser) async throws -> Bool {
        await prepareKeyboard()
        try Task.checkCancellation()
        await input.press([KeyCombo(modifiers: [.command], key: "l")])
        await settle(Self.keySettle)
        let deadline = ContinuousClock.now + Self.focusLandTimeout
        while true {
            try Task.checkCancellation()
            if await isAddressBarFocused(browserPID: browser.pid) { break }
            guard ContinuousClock.now < deadline else { return false }
            await settle(Self.focusLandPoll)
        }
        try Task.checkCancellation()
        await input.type(url.absoluteString)
        await input.press([KeyCombo(key: "return")])
        await settle(Self.keySettle)
        return true
    }

    /// Whether the keyboard focus is the address bar of the browser with `browserPID`.
    private func isAddressBarFocused(browserPID: pid_t) async -> Bool {
        let field = await ActuationAX.focusedField()
        guard let element = field.element else { return false }
        let pidMatches = ActuationAX.pid(of: element) == browserPID
        // Only walk the parents of something that could be an address bar.
        guard pidMatches, let role = field.role, AddressBarCheck.roles.contains(role) else { return false }
        let inWebArea = await ActuationAX.isInsideWebArea(element)
        return AddressBarCheck.accepts(role: role, inWebArea: inWebArea, pidMatches: pidMatches)
    }

    /// Runs a launcher call, turning its errors into feedback for the model; a decline and a
    /// cancellation pass through unchanged.
    private func launcherResult(_ body: () async throws -> AppLauncher.OpenResult) async throws -> AppLauncher.OpenResult {
        let result: AppLauncher.OpenResult
        do {
            result = try await body()
        } catch let error as ExecutorError {
            throw error // the user declined
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExecutorError.failed(error.localizedDescription)
        }
        try Task.checkCancellation()
        return result
    }

    /// Reports what `open` did. When its app isn't in front yet, keys are held for it so they
    /// don't land in the previous app; an `open` that did bring its app forward ends any hold.
    private func adoptOpenResult(_ result: AppLauncher.OpenResult, note: String?, generation gen: Int) {
        var message = result.message
        if let note { message += " (\(note))" }
        openedAppPID = result.pid
        if let pending = result.notFrontmost {
            keyboardHold = KeyboardTarget.Hold(pid: pending.pid, name: pending.name,
                                               observationStamp: resolver.lastObservation?.timestamp, generation: gen,
                                               setAt: ProcessInfo.processInfo.systemUptime)
            message += "; keys wait for it and are refused if another app stays in front"
        } else {
            keyboardHold = nil
        }
        addFeedback(message)
    }

    /// Types `text` in parts that end after a run of Tabs or Returns, because those keys can move
    /// focus (from a user name to a password field, say). The caller has checked `firstField`, where
    /// the first part goes; before each later part the new focus is announced and checked the same
    /// way, so `type "name\tpassword"` can't skip the password question.
    private func typeGuarded(_ text: String, firstField: ActuationAX.FocusedField, action: Action,
                             generation gen: Int) async throws {
        let pastes = input.willPaste(text)
        let parts = pastes ? [text] : Self.focusParts(of: text)
        var field = firstField
        for (index, part) in parts.enumerated() {
            if index > 0 {
                field = await focusedField(after: parts[index - 1], previous: field)
                try Task.checkCancellation()
                announce(action, Self.typeDescription(part, into: field))
                try await checkPasswordField(field, generation: gen)
            }
            await prepareKeyboard()
            try Task.checkCancellation()
            // The part ends with its Return: check what it would press, once the keyboard is back with the
            // app (a password question just asked leaves the focus in Freefall's panel, which reads as
            // unknown), and after the text before it is in: typing can enable a default button ("Type the
            // name to confirm" sheets, a Send that stays disabled while empty). A paste inserts newlines as
            // text and presses nothing.
            if !pastes, let newline = part.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
                let before = String(part[..<newline])
                if !before.isEmpty {
                    await input.type(before)
                    await settle(Self.keySettle)
                    await prepareKeyboard()
                    try Task.checkCancellation()
                }
                try await checkLiveKeyTarget("return", generation: gen)
                await input.type(String(part[newline...]))
            } else {
                await input.type(part)
            }
        }
        await settle(Self.typeSettle)
    }

    /// Presses `combos` in order, checking the live target (`checkLiveKeyTarget`) right before each
    /// unmodified Return or Space, after the keys before it have been pressed.
    private func pressCheckingLiveTargets(_ combos: [KeyCombo], generation gen: Int) async throws {
        var pending: [KeyCombo] = []
        for combo in combos {
            if LiveKeyCheck.isGuarded(combo) {
                if !pending.isEmpty {
                    await input.press(pending)
                    pending.removeAll()
                    await settle(Self.keySettle) // let the focus follow the keys before reading it
                    try Task.checkCancellation()
                }
                try await checkLiveKeyTarget(combo.key, generation: gen)
            }
            pending.append(combo)
        }
        await input.press(pending)
    }

    /// Asks before Return or Space (`key`) when what it would press now is a Send / Delete-style button,
    /// or a button accepting a warning in its sheet or dialog (`LiveKeyCheck`). The risk gate judged the
    /// screen from when the batch was sent; this sees a sheet an earlier command just opened and the
    /// window's default button. A target that can't be read asks nothing here (the gate's check stands),
    /// and an approved `confirm` or identical question right before covers it.
    private func checkLiveKeyTarget(_ key: String, generation gen: Int) async throws {
        guard let target = await ActuationAX.keyTarget(for: key) else { return }
        try Task.checkCancellation()
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "the app"
        guard let question = LiveKeyCheck.question(key: key, target: target, appName: appName) else { return }
        if let confirm = precedingConfirm, question.isCovered(byConfirm: confirm) { return }
        // A guarded shortcut just approved covers the default button it brings up when its executor-written
        // prompt names it ("Empty the Trash (⇧⌘⌫)?" then Return on Finder's “Empty Trash”). Used up here: one
        // approval, one press. Model-written confirms never take this route.
        if let last = lastExactApproval, ProcessInfo.processInfo.systemUptime - last.uptime < Self.approvalWindow,
           question.isCovered(byConfirm: last.prompt) {
            lastExactApproval = nil
            return
        }
        // Every risky press is approved on its own: an identical question later (a second Send) asks again.
        try await askUser(question.text, generation: gen)
        lastExactApproval = nil
        await prepareKeyboard() // a question takes the keyboard
        try Task.checkCancellation()
    }

    /// The focus after typing `part`, which ended with Tabs or Returns. When the keys probably
    /// moved focus (a Tab, or Return in a single-line field, as in a two-step sign-in), polls until
    /// it changes, because apps (web views especially) update their accessibility focus a frame or
    /// more later. Multi-line text areas keep focus, so they get a single quick read.
    private func focusedField(after part: String, previous: ActuationAX.FocusedField) async -> ActuationAX.FocusedField {
        let role = previous.role
        let mayMoveFocus = role != kAXTextAreaRole
            && (part.contains("\t") || role == kAXTextFieldRole || role == kAXComboBoxRole)
        guard mayMoveFocus else { return await ActuationAX.focusedField() }
        let deadline = ContinuousClock.now + Self.focusMoveTimeout
        var field: ActuationAX.FocusedField
        repeat {
            await settle(Self.focusPoll)
            field = await ActuationAX.focusedField()
        } while field.isSameElement(as: previous) && ContinuousClock.now < deadline && !Task.isCancelled
        return field
    }

    /// Splits text after each run of Tabs and Returns: `"user\tpass\n"` → `["user\t", "pass\n"]`.
    private static func focusParts(of text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var endsWithKey = false
        for character in text {
            let isKey = character == "\t" || character == "\n" || character == "\r" || character == "\r\n"
            if !isKey, endsWithKey {
                parts.append(current)
                current = ""
            }
            current.append(character)
            endsWithKey = isKey
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// The text up to the first Tab or Return run, for descriptions: later parts may go into a
    /// password field and are described when they are typed.
    private static func firstPart(of text: String) -> String {
        focusParts(of: text).first ?? text
    }

    /// The activity line for typing `text` into `field`; text bound for a field that is (or may
    /// be) a password field is never shown.
    private static func typeDescription(_ text: String, into field: ActuationAX.FocusedField) -> String {
        switch field.security {
        case .secure: return "Type into a password field"
        case .unknown: return "Type into the focused field"
        case .notSecure: return "Type “\(text.truncatedForDisplay(40))”"
        }
    }

    // MARK: - Targets

    /// Where `target` is now, for a click or `set`: a button or field whose live state says it is
    /// disabled is refused (acting on it would do nothing), after up to `ElementCheck.enabledWait` for
    /// it to turn enabled (a Next button that the text just typed enables can lag behind). An enabled
    /// or unreadable control costs nothing extra.
    private func resolveEnabled(_ target: Target) async throws -> ResolvedTarget {
        var refusal: String?
        let resolved = try await ElementCheck.untilEnabled { () -> ResolvedTarget? in
            do {
                return try resolve(target, requireEnabled: true)
            } catch let disabled as DisabledTarget {
                refusal = disabled.message
                return nil
            }
        }
        try Task.checkCancellation()
        guard let resolved else { throw ExecutorError.failed(refusal ?? "the target is disabled; look again") }
        return resolved
    }

    /// Where `target` is now. With `requireEnabled`, a button or field whose live state says it is
    /// disabled throws `DisabledTarget`.
    private func resolve(_ target: Target, requireEnabled: Bool = false) throws -> ResolvedTarget {
        switch target {
        case .element(let id):
            guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                throw ExecutorError.failed(Self.goneMessage(id))
            }
            guard let point = Self.onScreenPoint(in: frame) else {
                throw ExecutorError.failed("#\(id) is off screen; scroll it into view or look again")
            }
            try verify(element, id: id, at: point, requireEnabled: requireEnabled)
            return ResolvedTarget(point: point, element: element)
        case .point(let canvasPoint):
            let point = resolver.currentCanvas.toScreen(canvasPoint)
            guard ScreenGeometry.screen(containingQuartz: point) != nil else {
                throw ExecutorError.failed("\(Self.pointText(canvasPoint)) is outside the screen")
            }
            return ResolvedTarget(point: point, element: nil)
        }
    }

    /// Refuses to act on `#id` when it is no longer what the model saw: its role changed, its label changed in
    /// a way that matters (a "Cancel" that became "Delete": the risk gate judged the old label), it is a
    /// disabled button or field (with `requireEnabled`), or another window, sheet or app now covers it (the
    /// click would land on that instead). Reads that fail are not refusals.
    private func verify(_ element: ResolvedElement, id: Int, at point: CGPoint, requireEnabled: Bool) throws {
        guard let axElement = element.axElement else { return }
        if let live = ActuationAX.identity(of: axElement) {
            if requireEnabled,
               let refusal = ElementCheck.disabledRefusal(role: live.role ?? element.info.role, enabled: live.enabled,
                                                          id: id, label: live.label ?? element.info.label) {
                throw DisabledTarget(message: refusal)
            }
            if let role = live.role, !role.isEmpty, !element.info.role.isEmpty, role != element.info.role {
                throw ExecutorError.failed("#\(id) changed since you looked (it is now a different kind of element); look again")
            }
            if let label = live.label,
               ElementCheck.labelChangeMatters(role: element.info.role, old: element.info.label, new: label) {
                throw ExecutorError.failed("#\(id) changed from “\(element.info.label.truncatedForDisplay(30))” to “\(label.truncatedForDisplay(30))”; look again")
            }
        }
        switch ActuationAX.coverage(at: point, of: axElement, pid: element.pid) {
        case .coveredByApp(let name):
            throw ExecutorError.failed("#\(id) is covered by \(name); look again")
        case .coveredByWindow(let title):
            throw ExecutorError.failed("#\(id) is covered by \(title.map { "the window “\($0.truncatedForDisplay(30))”" } ?? "another window"); look again")
        case .coveredBySheet:
            throw ExecutorError.failed("#\(id) is behind an open sheet; use the sheet's buttons or close it, then look again")
        case .clear, .unknown:
            return
        }
    }

    /// The element's live frame from its AX handle (falling back to the observed frame); nil when
    /// the element is gone or has no size.
    private func currentFrame(of element: ResolvedElement) -> CGRect? {
        var frame = element.info.frame
        if let axElement = element.axElement {
            switch ActuationAX.currentFrame(of: axElement) {
            case .frame(let live): frame = live
            case .gone: return nil
            case .unavailable: break
            }
        }
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    /// The frame's center if it is on a display, else the center of its largest visible part.
    private static func onScreenPoint(in frame: CGRect) -> CGPoint? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if ScreenGeometry.screen(containingQuartz: center) != nil { return center }
        var best = CGRect.null
        for screen in NSScreen.screens {
            let visible = frame.intersection(ScreenGeometry.quartzFrame(of: screen))
            guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
            if best.isNull || visible.width * visible.height > best.width * best.height { best = visible }
        }
        return best.isNull ? nil : CGPoint(x: best.midX, y: best.midY)
    }

    private func elementInfo(for target: Target) -> UIElementInfo? {
        guard case .element(let id) = target else { return nil }
        return resolver.resolve(elementID: id)?.info
    }

    /// `“Send”`, `button #12` (no label), `#12` (unknown) or `640,412`.
    private func phrase(for target: Target) -> String {
        switch target {
        case .element(let id):
            guard let info = resolver.resolve(elementID: id)?.info else { return "#\(id)" }
            let label = info.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { return "“\(label.truncatedForDisplay(32))”" }
            return "\(ObservationFormatter.roleName(info.role, subrole: info.subrole)) #\(id)"
        case .point(let point):
            return Self.pointText(point)
        }
    }

    private static func pointText(_ point: CGPoint) -> String {
        "\(Int(point.x.rounded())),\(Int(point.y.rounded()))"
    }

    private static func goneMessage(_ id: Int) -> String {
        "#\(id) is no longer on screen; look again"
    }

    private static func clickVerb(button: MouseButton, count: Int) -> String {
        switch (button, count) {
        case (.right, _): return "Right-click"
        case (.middle, _): return "Middle-click"
        case (.left, 2): return "Double-click"
        case (.left, 3...): return "Triple-click"
        case (.left, _): return "Click"
        }
    }

    private static func scrollDescription(dx: Int, dy: Int) -> String {
        if dy != 0 { return "Scroll \(dy > 0 ? "down" : "up") \(abs(dy))" }
        return "Scroll \(dx > 0 ? "right" : "left") \(abs(dx))"
    }

    // MARK: - Annotations

    private func resolveAnnotation(_ annotation: Annotation) throws -> ResolvedAnnotation {
        let canvas = resolver.currentCanvas
        var rect: CGRect?
        if let canvasRect = annotation.rect {
            rect = canvas.toScreen(canvasRect.standardized)
        } else if let target = annotation.target {
            switch target {
            case .element(let id):
                guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                    throw ExecutorError.failed(Self.goneMessage(id))
                }
                rect = frame
            case .point(let canvasPoint):
                let point = canvas.toScreen(canvasPoint)
                let r = Self.pointAnnotationRadius
                rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
            }
        }
        return ResolvedAnnotation(kind: annotation.kind,
                                  rect: rect,
                                  points: annotation.points.map { canvas.toScreen($0) },
                                  label: annotation.label,
                                  color: Self.color(named: annotation.color))
    }

    /// Named system colors or `#RRGGBB` / `#RGB`; nil (overlay default) otherwise.
    private static func color(named raw: String?) -> NSColor? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else {
            return nil
        }
        switch name {
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "white": return .white
        case "black": return .black
        case "gray", "grey": return .systemGray
        case "cyan": return .systemCyan
        case "teal": return .systemTeal
        case "indigo": return .systemIndigo
        case "brown": return .systemBrown
        case "mint": return .systemMint
        default: break
        }
        guard name.hasPrefix("#") else { return nil }
        var hex = String(name.dropFirst())
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let value = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255,
                       alpha: 1)
    }

    // MARK: - Confirmation

    /// Asks before typing into a password field, or into a field whose kind couldn't be read,
    /// unless the `confirm` right before this action covers it or the user already approved that
    /// very field. Approving a password field covers that field only.
    private func checkPasswordField(_ field: ActuationAX.FocusedField, generation gen: Int) async throws {
        let prompt: String
        switch field.security {
        case .notSecure:
            return
        case .secure:
            if actionIsConfirmed || isApprovedPasswordField(field.element) { return }
            prompt = Self.passwordPrompt
        case .unknown:
            if actionIsConfirmed { return }
            prompt = Self.unknownFieldPrompt
        }
        try await askUser(prompt, generation: gen)
        lastExactApproval = nil
        if field.security == .secure, let element = field.element {
            approvedPasswordFields.append((element: element, uptime: ProcessInfo.processInfo.systemUptime))
        }
    }

    /// Whether the user approved typing into this password field within the approval window.
    private func isApprovedPasswordField(_ element: AXUIElement?) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        approvedPasswordFields.removeAll { now - $0.uptime >= Self.approvalWindow }
        guard let element else { return false }
        return approvedPasswordFields.contains { CFEqual($0.element, element) }
    }

    /// Asks with an executor-written prompt naming the exact step (a guarded shortcut, or an
    /// `open` that could run something). Only the same prompt approved just before, with no other
    /// approval in between, skips the question; a model-written `confirm` never does.
    private func requireExactApproval(_ prompt: String, generation gen: Int) async throws {
        if let last = lastExactApproval, last.prompt == prompt,
           ProcessInfo.processInfo.systemUptime - last.uptime < Self.approvalWindow {
            return
        }
        try await askUser(prompt, generation: gen)
        lastExactApproval = (prompt: prompt, uptime: ProcessInfo.processInfo.systemUptime)
    }

    /// Asks the user; throws `.declined` on "no", or `CancellationError` if the queue was
    /// cancelled while the question was up. Callers record what the approval covers.
    private func askUser(_ message: String, generation gen: Int) async throws {
        let approved = await delegate?.executorNeedsConfirmation(message) ?? false
        guard gen == generation, !Task.isCancelled else { throw CancellationError() }
        guard approved else { throw ExecutorError.declined(message) }
    }

    private struct GuardedShortcut {
        let modifiers: Set<KeyModifier>
        let key: String
        let finderOnly: Bool
        /// "{app}" is replaced with the frontmost app's name.
        let prompt: String
    }

    private static let guardedShortcuts: [GuardedShortcut] = [
        GuardedShortcut(modifiers: [.command], key: "q", finderOnly: false, prompt: "Quit {app} (⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .shift], key: "q", finderOnly: false, prompt: "Log out of your Mac (⇧⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .option, .shift], key: "q", finderOnly: false,
                        prompt: "Log out of your Mac immediately (⌥⇧⌘Q)?"),
        GuardedShortcut(modifiers: [.control, .command], key: "q", finderOnly: false, prompt: "Lock the screen (⌃⌘Q)?"),
        GuardedShortcut(modifiers: [.command, .option], key: "escape", finderOnly: false,
                        prompt: "Open the Force Quit window (⌥⌘⎋)?"),
        GuardedShortcut(modifiers: [.command], key: "delete", finderOnly: true,
                        prompt: "Move the selected items to the Trash (⌘⌫)?"),
        GuardedShortcut(modifiers: [.command, .shift], key: "delete", finderOnly: true, prompt: "Empty the Trash (⇧⌘⌫)?"),
        GuardedShortcut(modifiers: [.command, .option, .shift], key: "delete", finderOnly: true,
                        prompt: "Empty the Trash without asking (⌥⇧⌘⌫)?"),
    ]

    /// The confirmation prompt for the first guarded shortcut in `combos`, if any.
    private static func guardedShortcutPrompt(for combos: [KeyCombo]) -> String? {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let inFinder = frontmost?.bundleIdentifier == "com.apple.finder"
        for combo in combos {
            let modifiers = Set(combo.modifiers)
            guard let shortcut = guardedShortcuts.first(where: {
                $0.key == combo.key && $0.modifiers == modifiers && (!$0.finderOnly || inFinder)
            }) else { continue }
            return shortcut.prompt.replacingOccurrences(of: "{app}", with: frontmost?.localizedName ?? "the app")
        }
        return nil
    }

    /// App-scope guard for ⌘Q: refuse when the app this batch opened is not the
    /// frontmost app, so a predicted batch (`open "Spotify" → wait → key cmd+q`)
    /// can never quit whatever happens to be in front instead.
    private func appScopeRefusal(for combos: [KeyCombo]) -> String? {
        // Only plain ⌘Q (quit the app) is scope-checked: its target is "the frontmost
        // app", so a stale batch that opened X and then pressed ⌘Q while Y is frontmost
        // would quit the wrong app. `openedAppPID` is the app this batch opened.
        let isQuit = combos.contains { Set($0.modifiers) == [.command] && $0.key.lowercased() == "q" }
        guard isQuit, let openedAppPID else { return nil }
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard frontmost?.processIdentifier != openedAppPID else { return nil }
        let openedName = NSWorkspace.shared.runningApplications
            .first { $0.processIdentifier == openedAppPID }?.localizedName ?? "the opened app"
        let frontName = frontmost?.localizedName ?? "another app"
        return "⌘Q not sent: \(openedName) was opened but \(frontName) is in front. Look at the screen and try again."
    }
}

private extension Action {
    /// Kind name for logs (never includes typed text or labels).
    var actuationKind: String {
        switch self {
        case .click: return "click"
        case .move: return "move"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .type: return "type"
        case .set: return "set"
        case .key: return "key"
        case .open: return "open"
        case .wait: return "wait"
        case .look: return "look"
        case .say: return "say"
        case .annotate: return "annotate"
        case .clearAnnotations: return "clear"
        case .confirm: return "confirm"
        case .done: return "done"
        }
    }
}

private extension Duration {
    var actuationMilliseconds: Double {
        let parts = components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
