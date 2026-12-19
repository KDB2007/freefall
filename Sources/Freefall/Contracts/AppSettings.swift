import AppKit
import Combine
import FreefallCore

/// How quickly the agent glides the pointer before clicking.
enum MouseSpeed: String, CaseIterable, Identifiable {
    case instant, fast, balanced, deliberate

    var id: String { rawValue }

    /// Pointer glide duration before a click/drag.
    var glideDuration: TimeInterval {
        switch self {
        case .instant: return 0
        case .fast: return 0.07
        case .balanced: return 0.18
        case .deliberate: return 0.45
        }
    }

    var displayName: String {
        switch self {
        case .instant: return "Instant"
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .deliberate: return "Deliberate"
        }
    }
}

/// Global shortcut that shows/hides the Freefall panel.
enum HotKeyPreset: String, CaseIterable, Identifiable {
    case controlOptionSpace, controlSpace, optionSpace, commandShiftSpace

    var id: String { rawValue }

    /// Virtual key code (Space).
    var keyCode: UInt32 { 49 }

    /// Carbon modifier mask (cmdKey 0x0100, shiftKey 0x0200, optionKey 0x0800, controlKey 0x1000).
    var carbonModifiers: UInt32 {
        switch self {
        case .controlOptionSpace: return 0x1000 | 0x0800
        case .controlSpace: return 0x1000
        case .optionSpace: return 0x0800
        case .commandShiftSpace: return 0x0100 | 0x0200
        }
    }

    var displayName: String {
        switch self {
        case .controlOptionSpace: return "⌃⌥Space"
        case .controlSpace: return "⌃Space"
        case .optionSpace: return "⌥Space"
        case .commandShiftSpace: return "⇧⌘Space"
        }
    }
}

/// Model choices offered in the UI. For Claude Code models `id` is passed to `claude --model`; API models
/// use "<preset id>/<model>", split at the first slash ("openrouter/deepseek/deepseek-v4.1-flash" is the
/// model "deepseek/deepseek-v4.1-flash" on OpenRouter).
struct ModelChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String

    /// Models run by the local Claude Code CLI (your Claude subscription).
    static let claude: [ModelChoice] = [
        ModelChoice(id: "haiku", name: "Fastest", detail: "Claude Haiku 5.5 — lowest latency"),
        ModelChoice(id: "sonnet", name: "Balanced", detail: "Claude Sonnet 5.5 — smarter, still quick"),
        ModelChoice(id: "opus", name: "Smartest", detail: "Claude Opus 5.5 — best for hard tasks"),
    ]

    /// API models with a friendlier name than their model id.
    private static let friendly: [ModelChoice] = [
        ModelChoice(id: "minimax/DeepSeek-Flash", name: "DeepSeek Flash", detail: "DeepSeek V4.1 Flash on MiniMax — fast, uses your API key"),
        ModelChoice(id: "minimax/MiniMax-M3.1-Flash", name: "MiniMax Flash", detail: "MiniMax M3.1 Flash — uses your API key"),
        ModelChoice(id: "minimax/MiniMax-M3", name: "MiniMax M3", detail: "MiniMax M3 — uses your API key"),
    ]

    /// The id of an API model.
    static func apiID(preset: ModelPreset, model: String) -> String { "\(preset.id)/\(model)" }

    static func named(_ id: String) -> ModelChoice {
        if let known = claude.first(where: { $0.id == id }) ?? friendly.first(where: { $0.id == id }) { return known }
        if let preset = apiPreset(for: id) {
            let model = apiModel(for: id)
            let cost = preset.backend == .openCode
                ? (model.hasSuffix("-free") ? "free through OpenCode" : "through OpenCode")
                : preset.isLocal ? "runs on this Mac" : "uses your API key"
            return ModelChoice(id: id, name: shortName(model: model, preset: preset),
                               detail: "\(model.isEmpty ? "No model chosen" : model) on \(preset.title) — \(cost)")
        }
        return ModelChoice(id: id, name: id, detail: id)
    }

    /// The text of the model's menu item: "Fastest — Claude Haiku 5.5" for Claude Code, the friendly name
    /// or the full model id for API models (they are listed under their provider).
    var menuTitle: String {
        if ModelChoice.apiPreset(for: id) != nil {
            return ModelChoice.friendly.contains(self) ? name : ModelChoice.apiModel(for: id)
        }
        let model = detail.components(separatedBy: " — ").first ?? detail
        return model == name ? name : "\(name) — \(model)"
    }

    /// The API provider for a model id like "minimax/DeepSeek-Flash"; nil for Claude Code models.
    static func apiPreset(for id: String) -> ModelPreset? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        guard let preset = ModelPreset.preset(id: String(id[..<slash])), preset.backend != .claudeCode else { return nil }
        return preset
    }

    /// "minimax/DeepSeek-Flash" → "DeepSeek-Flash"; "openrouter/deepseek/deepseek-v4.1-flash" →
    /// "deepseek/deepseek-v4.1-flash".
    static func apiModel(for id: String) -> String {
        guard let slash = id.firstIndex(of: "/") else { return id }
        return String(id[id.index(after: slash)...])
    }

    /// A short label for the command bar's pill: the model id without its vendor folder
    /// ("deepseek/deepseek-v4.1-flash" → "deepseek-v4.1-flash"), at most 24 characters.
    static func shortName(model: String, preset: ModelPreset) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return preset.title }
        let last = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return last.count > 24 ? String(last.prefix(23)) + "…" : last
    }

    /// Up to `limit` suggested models of a provider, followed by `extra` ids not already listed.
    static func choices(for preset: ModelPreset, limit: Int = 5, including extra: [String] = []) -> [ModelChoice] {
        var ids = preset.models.prefix(limit).map { apiID(preset: preset, model: $0) }
        for id in extra where !ids.contains(id) && apiPreset(for: id)?.id == preset.id && !apiModel(for: id).isEmpty {
            ids.append(id)
        }
        return ids.map { named($0) }
    }
}

/// A titled group of models in the command bar's menu: Claude Code, then each usable API provider.
struct ModelMenuSection: Identifiable, Equatable {
    let id: String
    let title: String
    let choices: [ModelChoice]
}

/// Whether screenshots go to an API model. Automatic sends them unless the preset lists the model as
/// text-only; either way Freefall falls back to the element list if the model rejects an image.
enum ProviderImageMode: String, CaseIterable, Identifiable {
    case automatic, always, never

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .always: return "On"
        case .never: return "Off"
        }
    }
}

/// User preferences, persisted in UserDefaults. Read and written on the main actor.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    @Published var model: String {
        didSet {
            defaults.set(model, forKey: Keys.model)
            rememberModel(model)
        }
    }
    /// Base URL per provider id, for presets that allow one (Ollama, LM Studio, custom endpoints).
    /// Missing or empty = the preset's own URL.
    @Published var providerBaseURLs: [String: String] { didSet { defaults.set(providerBaseURLs, forKey: Keys.baseURLs) } }
    /// Screenshot sending per provider id (`ProviderImageMode` raw values); missing = automatic.
    @Published var providerImageModes: [String: String] { didSet { defaults.set(providerImageModes, forKey: Keys.imageModes) } }
    /// The last model used with each provider, so switching providers back and forth keeps the choice.
    /// "claude" holds the last Claude Code model.
    @Published private(set) var providerModels: [String: String] { didSet { defaults.set(providerModels, forKey: Keys.providerModels) } }
    @Published var effort: String { didSet { defaults.set(effort, forKey: Keys.effort) } }
    @Published var mouseSpeed: MouseSpeed { didSet { defaults.set(mouseSpeed.rawValue, forKey: Keys.mouseSpeed) } }
    @Published var screenshotPolicy: ScreenshotPolicy { didSet { defaults.set(screenshotPolicy.rawValue, forKey: Keys.screenshotPolicy) } }
    /// Canvas / screenshot width in pixels (1024, 1280 or 1568).
    @Published var screenshotWidth: Int { didSet { defaults.set(screenshotWidth, forKey: Keys.screenshotWidth) } }
    @Published var maxStepsPerTask: Int { didSet { defaults.set(maxStepsPerTask, forKey: Keys.maxSteps) } }
    @Published var customInstructions: String { didSet { defaults.set(customInstructions, forKey: Keys.custom) } }
    /// Override for the `claude` binary path; empty = auto-detect.
    @Published var claudePath: String { didSet { defaults.set(claudePath, forKey: Keys.claudePath) } }
    /// BCP-47 locale for speech recognition; empty = system language.
    @Published var voiceLocale: String { didSet { defaults.set(voiceLocale, forKey: Keys.voiceLocale) } }
    /// Seconds of silence after which spoken words are sent as an instruction.
    @Published var voiceCommitPause: Double { didSet { defaults.set(voiceCommitPause, forKey: Keys.voicePause) } }
    /// Speech-to-text engine: "auto" (WhisperKit if local model loads, else Apple), "apple", "whisperkit".
    @Published var speechEngine: String { didSet { defaults.set(speechEngine, forKey: Keys.speechEngine) } }
    @Published var speakReplies: Bool { didSet { defaults.set(speakReplies, forKey: Keys.speak) } }
    /// Keep the microphone open between tasks so follow-ups are spoken, not re-summoned.
    @Published var conversationMode: Bool { didSet { defaults.set(conversationMode, forKey: Keys.conversationMode) } }
    /// Play subtle ticks while the agent acts and a chime when a task finishes.
    @Published var soundCues: Bool { didSet { defaults.set(soundCues, forKey: Keys.soundCues) } }
    /// Route tasks by evidence: fast model for routine work, escalate after failures.
    @Published var modelRoutingEnabled: Bool { didSet { defaults.set(modelRoutingEnabled, forKey: Keys.modelRouting) } }
    /// Model id used for the fast routing tier (e.g. "opencode/deepseek-v4.1-flash-free").
    @Published var routingFastModel: String { didSet { defaults.set(routingFastModel, forKey: Keys.routingFastModel) } }
    /// Per-task model override from routing (not persisted). Nil = the user's selected model.
    /// Set before a task starts, cleared when it finishes; never changed mid-task.
    var routedModelOverride: String?
    /// Per-app confirmation policy by bundle id, raw values ("never"); missing = ask.
    @Published var confirmationPolicyRaw: [String: String] { didSet { defaults.set(confirmationPolicyRaw, forKey: Keys.confirmationPolicy) } }
    @Published var hotKey: HotKeyPreset { didSet { defaults.set(hotKey.rawValue, forKey: Keys.hotKey) } }
    /// Keep drawings on screen after a task finishes (until `clear` or a new task).
    @Published var keepAnnotations: Bool { didSet { defaults.set(keepAnnotations, forKey: Keys.keepAnnotations) } }
    /// Pause the agent while the user moves the mouse or types.
    @Published var pauseOnUserInput: Bool { didSet { defaults.set(pauseOnUserInput, forKey: Keys.pauseOnInput) } }
    /// Simple requests ("open Safari", "new tab") run at once, without a model turn.
    @Published var instantCommands: Bool { didSet { defaults.set(instantCommands, forKey: Keys.instantCommands) } }
    @Published var hasCompletedOnboarding: Bool { didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.onboarded) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        model = defaults.string(forKey: Keys.model) ?? "haiku"
        providerBaseURLs = defaults.dictionary(forKey: Keys.baseURLs) as? [String: String] ?? [:]
        providerImageModes = defaults.dictionary(forKey: Keys.imageModes) as? [String: String] ?? [:]
        providerModels = defaults.dictionary(forKey: Keys.providerModels) as? [String: String] ?? [:]
        effort = defaults.string(forKey: Keys.effort) ?? "low"
        mouseSpeed = MouseSpeed(rawValue: defaults.string(forKey: Keys.mouseSpeed) ?? "") ?? .fast
        screenshotPolicy = ScreenshotPolicy(rawValue: defaults.string(forKey: Keys.screenshotPolicy) ?? "") ?? .auto
        let width = defaults.integer(forKey: Keys.screenshotWidth)
        screenshotWidth = [1024, 1280, 1568].contains(width) ? width : 1280
        let steps = defaults.integer(forKey: Keys.maxSteps)
        maxStepsPerTask = steps > 0 ? steps : 40
        customInstructions = defaults.string(forKey: Keys.custom) ?? ""
        claudePath = defaults.string(forKey: Keys.claudePath) ?? ""
        voiceLocale = defaults.string(forKey: Keys.voiceLocale) ?? ""
        let pause = defaults.double(forKey: Keys.voicePause)
        voiceCommitPause = pause > 0 ? pause : 0.7
        speechEngine = defaults.string(forKey: Keys.speechEngine) ?? "auto"
        speakReplies = defaults.bool(forKey: Keys.speak)
        conversationMode = defaults.bool(forKey: Keys.conversationMode)
        soundCues = defaults.bool(forKey: Keys.soundCues)
        modelRoutingEnabled = defaults.bool(forKey: Keys.modelRouting)
        routingFastModel = defaults.string(forKey: Keys.routingFastModel) ?? "opencode/deepseek-v4.1-flash-free"
        confirmationPolicyRaw = defaults.dictionary(forKey: Keys.confirmationPolicy) as? [String: String] ?? [:]
        hotKey = HotKeyPreset(rawValue: defaults.string(forKey: Keys.hotKey) ?? "") ?? .controlOptionSpace
        keepAnnotations = defaults.object(forKey: Keys.keepAnnotations) as? Bool ?? true
        pauseOnUserInput = defaults.object(forKey: Keys.pauseOnInput) as? Bool ?? true
        instantCommands = defaults.object(forKey: Keys.instantCommands) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Keys.onboarded)
    }

    /// The API provider of the selected model, or nil when Claude Code runs it.
    var apiPreset: ModelPreset? { ModelChoice.apiPreset(for: model) }

    /// The model the next task will actually run: the routing override when one is set
    /// for this task, otherwise the user's selected model.
    var effectiveModelID: String { routedModelOverride ?? model }

    /// The API provider of the effective model (routing may cross providers, e.g. Claude
    /// Code → OpenCode for the fast tier). Session/backend selection uses this, never the
    /// persisted selection, so a routed task launches on the right backend.
    var effectiveAPIPreset: ModelPreset? { ModelChoice.apiPreset(for: effectiveModelID) }

    /// The snapshot the agent loop reads at the start of every turn.
    var agentSettings: AgentSettings {
        AgentSettings(model: effectiveModelID, effort: effort, maxStepsPerTask: maxStepsPerTask,
                      screenshotPolicy: screenshotPolicy, customInstructions: customInstructions,
                      claudePath: claudePath, instantCommands: instantCommands,
                      confirmationPolicy: confirmationPolicy, conversationMode: conversationMode,
                      speechEngine: speechEngine)
    }

    /// The per-app confirmation policy as the agent loop reads it.
    var confirmationPolicy: [String: ConfirmationPolicy] {
        confirmationPolicyRaw.compactMapValues { ConfirmationPolicy(rawValue: $0) }
    }

    /// The policy for one app (ask unless set to never).
    func confirmationPolicy(for bundleID: String) -> ConfirmationPolicy {
        confirmationPolicy[bundleID] ?? .ask
    }

    /// Sets one app's policy; ask (or nil) removes the entry, restoring the default.
    func setConfirmationPolicy(_ policy: ConfirmationPolicy?, for bundleID: String) {
        if policy == nil || policy == .ask {
            confirmationPolicyRaw.removeValue(forKey: bundleID)
        } else {
            confirmationPolicyRaw[bundleID] = policy?.rawValue ?? ConfirmationPolicy.never.rawValue
        }
    }

    // MARK: Providers

    /// The id the provider picker uses for Claude Code.
    static let claudeProviderID = "claude"

    /// The provider of the selected model: a preset id, or `claudeProviderID`.
    var providerID: String { apiPreset?.id ?? Self.claudeProviderID }

    /// Switches to a provider, restoring the model last used with it (else its default model).
    func selectProvider(_ id: String) {
        guard id != providerID else { return }
        if id == Self.claudeProviderID {
            let last = providerModels[Self.claudeProviderID] ?? ""
            model = ModelChoice.claude.contains { $0.id == last } ? last : "haiku"
        } else if let preset = ModelPreset.preset(id: id), preset.backend != .claudeCode {
            model = ModelChoice.apiID(preset: preset, model: providerModels[id] ?? preset.defaultModel)
        }
    }

    /// The model last used with a provider (its default model if none).
    func lastModel(for preset: ModelPreset) -> String {
        providerModels[preset.id] ?? preset.defaultModel
    }

    /// Whether a model of this provider was ever selected.
    func hasUsed(_ preset: ModelPreset) -> Bool { providerModels[preset.id] != nil }

    /// The base URL the user entered for a preset that allows one; nil = the preset's own.
    func customBaseURL(for preset: ModelPreset) -> URL? {
        guard preset.allowsCustomBaseURL else { return nil }
        return Self.parseBaseURL(providerBaseURLs[preset.id] ?? "")
    }

    /// Stores (or, when empty, clears) the base URL of a preset.
    func setBaseURL(_ text: String, for preset: ModelPreset) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (providerBaseURLs[preset.id] ?? "") != trimmed else { return }
        if trimmed.isEmpty { providerBaseURLs.removeValue(forKey: preset.id) } else { providerBaseURLs[preset.id] = trimmed }
    }

    /// The URL requests go to: the user's base URL, else the preset's.
    func baseURL(for preset: ModelPreset) -> URL { customBaseURL(for: preset) ?? preset.baseURL }

    /// The generic presets ship with a placeholder URL (api.example.com): they need the user's.
    func needsBaseURL(_ preset: ModelPreset) -> Bool {
        (preset == .custom || preset == .customOpenAI) && customBaseURL(for: preset) == nil
    }

    func imageMode(for preset: ModelPreset) -> ProviderImageMode {
        ProviderImageMode(rawValue: providerImageModes[preset.id] ?? "") ?? .automatic
    }

    func setImageMode(_ mode: ProviderImageMode, for preset: ModelPreset) {
        if mode == .automatic { providerImageModes.removeValue(forKey: preset.id) } else { providerImageModes[preset.id] = mode.rawValue }
    }

    /// Whether requests to this provider (at its effective base URL) need an API key. False for Ollama,
    /// LM Studio and OpenAI-compatible servers on this Mac or the local network.
    func requiresAPIKey(_ preset: ModelPreset) -> Bool {
        preset.makeConfig(model: "m", systemPrompt: "", baseURL: baseURL(for: preset)).requiresAPIKey
    }

    /// A configuration for an API model id ("<preset>/<model>"), with Freefall's system prompt, the user's
    /// base URL and screenshot choice for that provider, and `apiKey`. nil for Claude Code models.
    /// `baseURLOverride` (debug modes' `--base-url`) wins over the saved base URL; those modes then pass
    /// only a key from the environment, never a saved one.
    func apiModelConfig(for modelID: String, apiKey: String, baseURLOverride: URL? = nil) -> HTTPModelConfig? {
        guard let preset = ModelChoice.apiPreset(for: modelID) else { return nil }
        var config = preset.agentConfig(model: ModelChoice.apiModel(for: modelID), apiKey: apiKey,
                                        customInstructions: customInstructions,
                                        baseURL: baseURLOverride ?? customBaseURL(for: preset))
        switch imageMode(for: preset) {
        case .automatic: break
        case .always: config.sendsImages = true
        case .never: config.sendsImages = false
        }
        return config
    }

    /// What keeps an API provider from working, as a sentence for the user, or nil when it's ready.
    /// Checks only local state (base URL, key, model); never the network.
    func providerSetupProblem(_ preset: ModelPreset, model: String, hasKey: Bool) -> String? {
        if needsBaseURL(preset) {
            return "Enter the base URL for \(preset.title) in Freefall Settings."
        }
        let name = preset.makeConfig(model: model, systemPrompt: "", baseURL: baseURL(for: preset)).providerName
        if requiresAPIKey(preset) && !hasKey {
            return "Add your \(name) API key in Freefall Settings."
        }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Choose a model for \(name) in Freefall Settings."
        }
        return nil
    }

    /// Accepts "host:port/path" too: adds http:// for this Mac, the local network (the hosts
    /// `isLocalNetwork` accepts) and bare host names ("macmini:11434"), where self-hosted servers speak
    /// plain http, and https:// otherwise. nil if not http(s).
    nonisolated static func parseBaseURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let provisional = URL(string: "http://" + trimmed)
            let host = provisional?.host ?? ""
            let plain = (provisional.map(isLocalNetwork) ?? false) || (!host.isEmpty && !host.contains("."))
            trimmed = (plain ? "http://" : "https://") + trimmed
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Whether `url` points at this Mac (the same hosts as `HTTPModelConfig`'s loopback check).
    nonisolated static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
    }

    /// Whether `url` points at this Mac or the local network (`*.local`, `*.lan`, `*.home.arpa`, private
    /// IPv4 ranges): exactly the hosts where an OpenAI-compatible server needs no key, so the two never disagree.
    nonisolated static func isLocalNetwork(_ url: URL) -> Bool {
        !HTTPModelConfig(backend: .openAI, baseURL: url, model: "", systemPrompt: "").requiresAPIKey
    }

    private func rememberModel(_ id: String) {
        let key = ModelChoice.apiPreset(for: id)?.id ?? Self.claudeProviderID
        let value = key == Self.claudeProviderID ? id : ModelChoice.apiModel(for: id)
        if providerModels[key] != value { providerModels[key] = value }
    }

    private enum Keys {
        static let model = "model"
        static let baseURLs = "providerBaseURLs"
        static let imageModes = "providerImageModes"
        static let providerModels = "providerModels"
        static let effort = "effort"
        static let mouseSpeed = "mouseSpeed"
        static let screenshotPolicy = "screenshotPolicy"
        static let screenshotWidth = "screenshotWidth"
        static let maxSteps = "maxStepsPerTask"
        static let custom = "customInstructions"
        static let claudePath = "claudePath"
        static let voiceLocale = "voiceLocale"
        static let voicePause = "voiceCommitPause"
        static let speechEngine = "speechEngine"
        static let soundCues = "soundCues"
        static let modelRouting = "modelRoutingEnabled"
        static let routingFastModel = "routingFastModel"
        static let speak = "speakReplies"
        static let conversationMode = "conversationMode"
        static let confirmationPolicy = "confirmationPolicy"
        static let hotKey = "hotKey"
        static let keepAnnotations = "keepAnnotations"
        static let pauseOnInput = "pauseOnUserInput"
        static let instantCommands = "instantCommands"
        static let onboarded = "hasCompletedOnboarding"
    }
}
