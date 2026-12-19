import Foundation
import FreefallCore

/// Provider state shared by Settings, onboarding, the command bar's menu and the setup hint:
/// which API providers are usable right now, and what the selected one still needs.
@MainActor
extension AppSettings {
    /// True when the provider has what it needs locally: a base URL (generic presets) and a key
    /// (unless it takes none). Says nothing about whether the server answers.
    func isProviderUsable(_ preset: ModelPreset, keys: APIKeyStore) -> Bool {
        !needsBaseURL(preset) && (!requiresAPIKey(preset) || keys.hasKey(for: preset.id))
    }

    /// What the selected API model still needs, or nil (also nil for Claude Code models).
    func apiSetupProblem(keys: APIKeyStore) -> String? {
        guard let preset = apiPreset else { return nil }
        return providerSetupProblem(preset, model: ModelChoice.apiModel(for: model), hasKey: keys.hasKey(for: preset.id))
    }

    /// The effective model's configuration with its key, or nil for Claude Code models.
    /// Uses the routing override when set, so a routed task builds the config for the
    /// model it will actually run (which may be on another provider than the selection).
    func selectedAPIConfig(keys: APIKeyStore) -> HTTPModelConfig? {
        guard let preset = effectiveAPIPreset else { return nil }
        return apiModelConfig(for: effectiveModelID, apiKey: keys.key(for: preset.id))
    }

    /// The command bar's model menu: Claude Code's models, then one section per API provider that is
    /// usable with its suggested models (at most 5), the model last used with it and the selected one.
    /// Usable = a key is saved, or none is needed and the provider was used before (so an Ollama nobody
    /// installed doesn't show up). The selected model always appears, even if its provider isn't set up.
    func modelMenuSections(keys: APIKeyStore) -> [ModelMenuSection] {
        var claude = ModelChoice.claude
        if apiPreset == nil, !claude.contains(where: { $0.id == model }) { claude.append(ModelChoice.named(model)) }
        var sections = [ModelMenuSection(id: Self.claudeProviderID, title: "Claude Code", choices: claude)]
        for preset in ModelPreset.all where preset.backend != .claudeCode {
            let selected = apiPreset?.id == preset.id
            let wanted = requiresAPIKey(preset) || hasUsed(preset)
            guard selected || (wanted && isProviderUsable(preset, keys: keys)) else { continue }
            let extra = [ModelChoice.apiID(preset: preset, model: lastModel(for: preset))] + (selected ? [model] : [])
            let choices = ModelChoice.choices(for: preset, including: extra)
            guard !choices.isEmpty else { continue }
            sections.append(ModelMenuSection(id: preset.id, title: preset.title, choices: choices))
        }
        return sections
    }
}
