import AppKit
import SwiftUI
import FreefallCore

/// The Settings window: a SwiftUI form bound directly to `AppSettings`.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let window: UIEditableWindow
    private let permissionMonitor: UIPermissionMonitor
    private let claudeStatus: UIClaudeStatusModel
    private var hasBeenShown = false
    private let autosavesFrame: Bool

    /// `autosavesFrame: false` (debug snapshots) leaves the user's saved window frame alone.
    init(settings: AppSettings, claudeStatus: @escaping () async -> ClaudeStatus, permissions: PermissionsProviding,
         autosavesFrame: Bool = true, smokeTest: (() async -> (ok: Bool, report: String))? = nil) {
        self.autosavesFrame = autosavesFrame
        permissionMonitor = UIPermissionMonitor(permissions: permissions)
        self.claudeStatus = UIClaudeStatusModel(fetch: claudeStatus)
        window = UIEditableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true)
        super.init()

        window.title = "Freefall Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 460, height: 420)
        if autosavesFrame { window.setFrameAutosaveName("FreefallSettingsWindow") }
        let host = NSHostingView(rootView: SettingsView(
            settings: settings, permissions: permissionMonitor, claude: self.claudeStatus,
            onDone: { [weak window] in window?.close() }, smokeTest: smokeTest))
        // Only enforce the minimum size; the user may resize the window freely.
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.delegate = self
    }

    /// Shows the window and activates Freefall (it is a normal window).
    func show() {
        if !hasBeenShown {
            hasBeenShown = true
            if !autosavesFrame || !window.setFrameUsingName("FreefallSettingsWindow") { window.center() }
        }
        keepOnScreen()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        permissionMonitor.setActive(true)
        if !claudeStatus.isChecking { claudeStatus.recheck() }
    }

    /// A saved frame from another display, or one taller than this screen, can put the title bar
    /// (and its close button) out of reach: shrink and move the window into the visible area.
    private func keepOnScreen() {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: false) }
    }

    /// Debug (`--panel-snapshot`): renders the window's content to a PNG.
    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    func close() { window.close() }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        permissionMonitor.setActive(false)
        // Don't leave Freefall active without a window: typing (the user's and the agent's) would
        // go nowhere instead of to the app they were using.
        if !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }) {
            UIActivation.yieldToPreviousApp()
        }
    }

    /// Polls permissions only while the window can actually be seen.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        permissionMonitor.setActive(window.isVisible && window.occlusionState.contains(.visible))
    }
}

// MARK: - Form

private struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject private var keys = APIKeyStore.shared
    @StateObject private var providerState = UIProviderSetupState()
    /// Closes the window (Done button, Esc).
    var onDone: () -> Void = {}
    /// Runs a safe one-turn check (observe + model, nothing executed); nil hides the button.
    var smokeTest: (() async -> (ok: Bool, report: String))?
    @State private var smokeRunning = false
    @State private var smokeReport = ""
    @State private var smokeOK = false

    private static let efforts = ["low", "medium", "high"]
    private static let screenshotWidths = [1024, 1280, 1568]
    private static let languages: [(id: String, name: String)] = [
        ("", "System"), ("en-US", "English (US)"), ("en-GB", "English (UK)"), ("es-ES", "Spanish"),
        ("fr-FR", "French"), ("de-DE", "German"), ("it-IT", "Italian"), ("pt-BR", "Portuguese (Brazil)"),
        ("ja-JP", "Japanese"), ("ko-KR", "Korean"), ("zh-CN", "Chinese (Simplified)"), ("hi-IN", "Hindi"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            form
            Divider()
            HStack {
                Text("Changes are saved as you make them.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.cancelAction) // Esc also closes
                    .controlSize(.large)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 460, minHeight: 420)
    }

    private var form: some View {
        Form {
            healthSection
            providerSection
            if settings.apiPreset == nil { claudeSection }
            behaviorSection
            voiceSection
            confirmationSection
            Section("Shortcut") {
                Picker("Open Freefall", selection: $settings.hotKey) {
                    ForEach(HotKeyPreset.allCases) { Text($0.displayName).tag($0) }
                }
            }
            customInstructionsSection
            permissionsSection
        }
        .formStyle(.grouped)
        .onAppear(perform: resetProviderState)
        .onChange(of: settings.providerID) { _, _ in resetProviderState() }
    }

    /// At-a-glance readiness: permissions granted, model usable, plus the safe smoke test
    /// (one observe + model turn that executes nothing) and the activity log.
    private var healthSection: some View {
        Section("Health") {
            LabeledContent("Permissions", value: "\(grantedCount)/\(PermissionKind.allCases.count) granted")
            LabeledContent("Model", value: modelHealth)
            HStack(spacing: 10) {
                if smokeTest != nil {
                    Button(smokeRunning ? "Testing\u{2026}" : "Run smoke test") { runSmokeTest() }
                        .disabled(smokeRunning)
                    if !smokeReport.isEmpty {
                        Text(smokeOK ? "Passed \u{2014} nothing was clicked or typed." : "Failed \u{2014} see report below.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(smokeOK ? Color.primary : .secondary)
                    }
                }
                Spacer()
                Button("Open activity log") { ActivityLog.open() }
            }
            if !smokeReport.isEmpty {
                Text(smokeReport)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private var grantedCount: Int {
        PermissionKind.allCases.filter { permissions.state($0) == .granted }.count
    }

    private var modelHealth: String {
        if let preset = settings.apiPreset {
            return settings.apiSetupProblem(keys: keys) ?? "Ready (\(preset.title))"
        }
        guard let status = claude.status else { return claude.isChecking ? "Checking\u{2026}" : "Not checked" }
        return status.isInstalled && status.loggedIn ? "Ready (Claude Code)" : (status.isInstalled ? "Not signed in" : "Not installed")
    }

    private func runSmokeTest() {
        guard let smokeTest, !smokeRunning else { return }
        smokeRunning = true
        Task {
            let result = await smokeTest()
            smokeOK = result.ok
            smokeReport = result.report
            smokeRunning = false
        }
    }

    /// Provider picker (Claude Code first, then every API preset) and the chosen provider's setup.
    private var providerSection: some View {
        Section {
            Picker("Provider", selection: Binding(get: { settings.providerID },
                                                  set: { settings.selectProvider($0) })) {
                Text("Claude Code (subscription)").tag(AppSettings.claudeProviderID)
                Divider()
                ForEach(ModelPreset.all) { Text($0.title).tag($0.id) }
            }
            if let preset = settings.apiPreset {
                UIProviderSetup(preset: preset, settings: settings, keys: keys, state: providerState)
            } else {
                Picker("Model", selection: $settings.model) {
                    ForEach(claudeChoices) { Text($0.menuTitle).tag($0.id) }
                }
                Picker("Effort", selection: $settings.effort) {
                    ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Toggle("Route by evidence: fast model first, escalate after failures", isOn: $settings.modelRoutingEnabled)
            if settings.modelRoutingEnabled {
                TextField("Fast model", text: $settings.routingFastModel,
                          prompt: Text("opencode/deepseek-v4.1-flash-free"))
                Text("Routine tasks start on the fast model; a failed or step-limited task escalates the next one. Decisions are logged in the activity log.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("AI provider")
        } footer: {
            Text(settings.apiPreset.map { settings.privacyNote(for: $0) }
                 ?? "Uses the Claude Code CLI with your Claude subscription. What Freefall sees on screen is sent to Anthropic; password fields never are.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func resetProviderState() {
        if let preset = settings.apiPreset, providerState.presetID != preset.id {
            providerState.reset(for: preset, settings: settings)
        }
    }

    private var behaviorSection: some View {
        Section("Behavior") {
            Picker("Mouse speed", selection: $settings.mouseSpeed) {
                ForEach(MouseSpeed.allCases) { Text($0.displayName).tag($0) }
            }
            Picker("Screenshots", selection: $settings.screenshotPolicy) {
                Text("Auto").tag(ScreenshotPolicy.auto)
                Text("Always").tag(ScreenshotPolicy.always)
                Text("Never").tag(ScreenshotPolicy.never)
            }
            .pickerStyle(.segmented)
            Picker("Screenshot width", selection: $settings.screenshotWidth) {
                ForEach(screenshotWidths, id: \.self) { Text("\($0) px").tag($0) }
            }
            .pickerStyle(.segmented)
            Stepper(value: $settings.maxStepsPerTask, in: 5...200, step: 5) {
                LabeledContent("Max steps per task", value: "\(settings.maxStepsPerTask)")
            }
            Toggle("Pause when I use the mouse or keyboard", isOn: $settings.pauseOnUserInput)
            Toggle("Run simple requests instantly (“open Safari”, “new tab”, “scroll down”)", isOn: $settings.instantCommands)
            Toggle("Keep drawings after a task", isOn: $settings.keepAnnotations)
        }
    }

    private var voiceSection: some View {
        Section("Voice") {
            Picker("Language", selection: $settings.voiceLocale) {
                ForEach(languages, id: \.id) { Text($0.name).tag($0.id) }
            }
            LabeledContent("Send after a pause of") {
                HStack(spacing: 10) {
                    Slider(value: $settings.voiceCommitPause, in: 0.4...1.5, step: 0.05)
                        .frame(maxWidth: 200)
                    Text(String(format: "%.2f s", settings.voiceCommitPause))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }
            }
            Picker("Speech engine", selection: $settings.speechEngine) {
                Text("Auto (Local if available)").tag("auto")
                Text("Apple (Cloud/On-Device)").tag("apple")
                Text("Local (WhisperKit)").tag("whisperkit")
            }
            .pickerStyle(.menu)
            Text(SpeechService.localModelStatusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Toggle("Speak replies", isOn: $settings.speakReplies)
            Toggle("Play action sounds (tick while acting, chime when done)", isOn: $settings.soundCues)
            Toggle("Keep listening between tasks", isOn: $settings.conversationMode)
        }
    }

    private var customInstructionsSection: some View {
        Section {
            TextEditor(text: $settings.customInstructions)
                .font(.system(size: 13))
                .frame(minHeight: 90)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if settings.customInstructions.isEmpty {
                        Text("e.g. Prefer keyboard shortcuts. My browser is Safari.")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
        } header: {
            Text("Custom instructions")
        } footer: {
            Text("Added to every task.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var claudeSection: some View {
        Section("Claude Code CLI") {
            UIClaudeStatusRows(claude: claude)
            TextField("CLI path", text: $settings.claudePath, prompt: Text("Auto-detect"))
                .font(.system(size: 12, design: .monospaced))
                .onSubmit { claude.recheck() }
            VStack(alignment: .leading, spacing: 6) {
                Text("Freefall uses the Claude Code you already use in Terminal, with your subscription. If it isn't signed in, run claude in Terminal once and sign in.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                UICommandSnippet(command: "claude")
            }
        }
    }

    /// Per-app confirmation policy: apps the user trusts skip Freefall's own safety prompts.
    private var confirmationSection: some View {
        Section {
            ForEach(settings.confirmationPolicyRaw.keys.sorted(), id: \.self) { bundleID in
                HStack(spacing: 10) {
                    Text(bundleID)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Picker("Confirmations", selection: policyBinding(bundleID)) {
                        Text("Ask").tag(ConfirmationPolicy.ask)
                        Text("Never ask").tag(ConfirmationPolicy.never)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                    Button {
                        settings.setConfirmationPolicy(nil, for: bundleID)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove \(bundleID)")
                }
            }
            HStack(spacing: 10) {
                Button("Never ask in frontmost app") {
                    if let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
                        settings.setConfirmationPolicy(.never, for: bundleID)
                    }
                }
                Button("Reset all") { settings.confirmationPolicyRaw = [:] }
                    .disabled(settings.confirmationPolicyRaw.isEmpty)
            }
        } header: {
            Text("Confirmations by app")
        } footer: {
            Text("Freefall asks before sending, submitting or deleting. In an app you trust, Never ask stops those prompts there. Password steps, destructive shortcuts and asks written by the model itself still ask.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func policyBinding(_ bundleID: String) -> Binding<ConfirmationPolicy> {
        Binding(
            get: { settings.confirmationPolicy(for: bundleID) },
            set: { settings.setConfirmationPolicy($0, for: bundleID) })
    }

    private var permissionsSection: some View {
        Section("Permissions") {
            ForEach(PermissionKind.allCases) { kind in
                UIPermissionRow(
                    title: kind.displayName,
                    detail: kind.purpose,
                    state: permissions.state(kind),
                    isRequesting: permissions.requesting.contains(kind),
                    onGrant: { permissions.request(kind) },
                    onOpenSettings: { permissions.openSystemSettings(kind) })
            }
        }
    }

    private var claudeChoices: [ModelChoice] {
        ModelChoice.claude.contains { $0.id == settings.model } ? ModelChoice.claude : ModelChoice.claude + [ModelChoice.named(settings.model)]
    }

    private var efforts: [String] {
        Self.efforts.contains(settings.effort) ? Self.efforts : Self.efforts + [settings.effort]
    }

    private var screenshotWidths: [Int] {
        Self.screenshotWidths.contains(settings.screenshotWidth) ? Self.screenshotWidths : Self.screenshotWidths + [settings.screenshotWidth]
    }

    private var languages: [(id: String, name: String)] {
        Self.languages.contains { $0.id == settings.voiceLocale }
            ? Self.languages
            : Self.languages + [(settings.voiceLocale, Locale.current.localizedString(forIdentifier: settings.voiceLocale) ?? settings.voiceLocale)]
    }
}

/// Path, version and sign-in state of the local Claude Code CLI, with a Re-check button.
struct UIClaudeStatusRows: View {
    @ObservedObject var claude: UIClaudeStatusModel

    var body: some View {
        LabeledContent("Status") {
            HStack(spacing: 8) {
                if claude.isChecking {
                    ProgressView().controlSize(.small)
                }
                Text(summary).foregroundStyle(claude.isReady ? .primary : .secondary)
                Button("Re-check") { claude.recheck() }
                    .disabled(claude.isChecking)
            }
        }
        if let status = claude.status {
            LabeledContent("Path") {
                Text(status.cliPath ?? "Not found")
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let version = status.version {
                LabeledContent("Version", value: version)
            }
            if let detail = status.detail, !detail.isEmpty, !claude.isReady {
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summary: String {
        guard let status = claude.status else { return claude.isChecking ? "Checking…" : "Not checked" }
        guard status.isInstalled else { return "Not installed" }
        guard status.loggedIn else { return "Not signed in" }
        if let method = status.authMethod, !method.isEmpty, method != "none" {
            return "Signed in (\(method))"
        }
        return "Signed in"
    }
}
