import Foundation

/// Evidence from recent tasks that model routing decides on. Updated by the app layer as
/// tasks finish; read fresh before each new task. Pure data — no I/O, no clocks.
public struct RoutingEvidence: Equatable, Sendable {
    /// Consecutive tasks that finished unsuccessfully (error or stopped). Reset on success.
    public var consecutiveFailures: Int
    /// The previous task hit the per-task step limit.
    public var lastTaskHitStepLimit: Bool
    /// Duration of the previous model task in milliseconds, when known.
    public var lastTurnMs: Int?

    public init(consecutiveFailures: Int = 0, lastTaskHitStepLimit: Bool = false, lastTurnMs: Int? = nil) {
        self.consecutiveFailures = consecutiveFailures
        self.lastTaskHitStepLimit = lastTaskHitStepLimit
        self.lastTurnMs = lastTurnMs
    }
}

/// Which model tier a task should run on.
public enum RoutingTier: Equatable, Sendable {
    /// The fast/cheap model (e.g. a free OpenCode model) for routine work.
    case fast
    /// The user's selected default model.
    case standard
    /// A stronger model than the default, after failures or a step-limit hit.
    case escalated
}

/// Evidence-based model routing: routine tasks start on the fast model; a failed or
/// step-limited task escalates the *next* task; a slow previous task is not downgraded.
/// Decisions are per-task (between tasks only) — never mid-task, where switching would
/// discard the conversation the history belongs to.
public enum RoutingPolicy {

    /// How long the previous task may have taken before we stop trying the fast tier.
    public static let slowTurnThresholdMs = 90_000

    public static func decide(evidence: RoutingEvidence, enabled: Bool) -> RoutingTier {
        guard enabled else { return .standard }
        if evidence.consecutiveFailures > 0 || evidence.lastTaskHitStepLimit {
            return .escalated
        }
        if let lastTurnMs = evidence.lastTurnMs, lastTurnMs > slowTurnThresholdMs {
            return .standard
        }
        return .fast
    }

    /// The concrete model id for a tier. The fast tier falls back to the standard model
    /// when no fast model is configured.
    public static func resolveModel(tier: RoutingTier, standardModel: String, fastModel: String) -> String {
        switch tier {
        case .fast:
            let fast = fastModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return fast.isEmpty ? standardModel : fast
        case .standard:
            return standardModel
        case .escalated:
            return escalatedModel(for: standardModel)
        }
    }

    /// One rung up the ladder from `model`. Claude Code models climb haiku → sonnet →
    /// opus; free OpenCode models climb to sonnet; anything else stays as-is (already the
    /// strongest known rung, or an API model whose "stronger" sibling this code can't know).
    public static func escalatedModel(for model: String) -> String {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        switch id {
        case "haiku":
            return "sonnet"
        case "sonnet":
            return "opus"
        case "opus":
            return "opus"
        default:
            if id.hasSuffix("-free") {
                return "sonnet"
            }
            // API ids are "<preset>/<model>"; climb when the model part is a Claude rung.
            if let slash = id.firstIndex(of: "/") {
                let tail = String(id[id.index(after: slash)...])
                let climbed = escalatedModel(for: tail)
                if climbed != tail {
                    return String(id[...slash]) + climbed
                }
            }
            return id
        }
    }
}