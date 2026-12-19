import Foundation

/// What one OpenCode server event means for the turn being run (`OpenCodeTurnReader`).
public enum OpenCodeTurnSignal: Sendable, Equatable {
    /// Visible reply text (never the model's reasoning).
    case text(String)
    /// The assistant message finished; `finish` is OpenCode's reason ("stop", "length", …).
    case usage(input: Int?, output: Int?, cacheRead: Int?, finish: String?)
    /// The session went idle: the turn is over.
    case idle
    /// The turn failed, with OpenCode's message.
    case failed(String)
    /// OpenCode is retrying a failed request (rate limit, free limit, server error…). Freefall gives up
    /// instead: OpenCode would retry for minutes while the user waits.
    case retrying(String)
    /// The model called a tool and OpenCode asks whether it may run (`permission.asked`). Freefall always
    /// rejects: until someone answers, the tool doesn't run.
    case permissionAsked(requestID: String, permission: String)
}

/// Reads the server-sent events of `opencode serve` (`GET /event`, one JSON object per `data:` line) for
/// one session and turns them into `OpenCodeTurnSignal`s. Pure and synchronous, so it can be tested with
/// recorded events.
///
/// The events it uses:
/// - `message.updated` (`info.role`, `info.id`, `info.error`, `info.tokens`, `info.finish`, `info.time.completed`);
/// - `message.part.updated` (`part.id`, `part.type`: "text", "reasoning", "step-start", …; `part.messageID`; `part.text`);
/// - `message.part.delta` (`partID`, `messageID`, `field`, `delta`);
/// - `session.status` (`status.type`: "busy", "idle", "retry" with `status.message`), `session.idle`, `session.error`;
/// - `permission.asked` / `permission.v2.asked` (`id`, `permission` or `action`).
///
/// Reply text is taken from text parts of assistant messages only: the user's own message and the
/// model's reasoning (a "reasoning" part) arrive through the same events.
public struct OpenCodeTurnReader {
    public let sessionID: String
    private var assistantMessages: Set<String> = []
    private var userMessages: Set<String> = []
    private var partTypes: [String: String] = [:]
    private var partMessages: [String: String] = [:]
    /// Characters of each text part already reported (deltas, or the full text of a part that came whole).
    private var emitted: [String: Int] = [:]
    /// Deltas for a part not announced yet, reported once it turns out to be reply text.
    private var pending: [String: [(messageID: String, text: String)]] = [:]
    private var reportedUsage: Set<String> = []

    public init(sessionID: String) {
        self.sessionID = sessionID
    }

    /// Decodes one SSE line (`data: {...}`); other lines (comments, `event:`, blank) give nothing.
    public mutating func read(line: String) -> [OpenCodeTurnSignal] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return [] }
        let json = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let data = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return read(event: event)
    }

    public mutating func read(event: [String: Any]) -> [OpenCodeTurnSignal] {
        guard let type = event["type"] as? String,
              let properties = event["properties"] as? [String: Any] else { return [] }
        let session = properties["sessionID"] as? String
            ?? ((properties["info"] as? [String: Any])?["sessionID"] as? String)
            ?? ((properties["part"] as? [String: Any])?["sessionID"] as? String)
        guard session == sessionID else { return [] }

        switch type {
        case "message.updated":
            return messageUpdated(properties["info"] as? [String: Any] ?? [:])
        case "message.part.updated":
            return partUpdated(properties["part"] as? [String: Any] ?? [:])
        case "message.part.delta":
            guard (properties["field"] as? String ?? "text") == "text",
                  let partID = properties["partID"] as? String,
                  let messageID = properties["messageID"] as? String,
                  let delta = properties["delta"] as? String, !delta.isEmpty else { return [] }
            guard let partType = partTypes[partID] else {
                pending[partID, default: []].append((messageID, delta))
                return []
            }
            guard partType == "text", isAssistant(messageID) else { return [] }
            emitted[partID, default: 0] += delta.count
            return [.text(delta)]
        case "session.status":
            let status = properties["status"] as? [String: Any] ?? [:]
            switch status["type"] as? String {
            case "idle": return [.idle]
            case "retry":
                let message = status["message"] as? String ?? ""
                return [.retrying(message.isEmpty ? "OpenCode is retrying a failed request." : message)]
            default: return []
            }
        case "session.idle":
            return [.idle]
        case "permission.asked", "permission.v2.asked":
            guard let id = properties["id"] as? String, !id.isEmpty else { return [] }
            let permission = properties["permission"] as? String ?? properties["action"] as? String ?? "a tool"
            return [.permissionAsked(requestID: id, permission: permission)]
        case "session.error":
            let error = properties["error"] as? [String: Any] ?? [:]
            if error["name"] as? String == "MessageAbortedError" { return [] }
            return [.failed(Self.message(of: error))]
        default:
            return []
        }
    }

    private func isAssistant(_ messageID: String) -> Bool {
        // A part of a message whose role is not known yet counts as the reply unless it is the user's.
        assistantMessages.contains(messageID) || !userMessages.contains(messageID)
    }

    private mutating func messageUpdated(_ info: [String: Any]) -> [OpenCodeTurnSignal] {
        guard let id = info["id"] as? String else { return [] }
        if info["role"] as? String == "user" {
            userMessages.insert(id)
            return []
        }
        guard info["role"] as? String == "assistant" else { return [] }
        assistantMessages.insert(id)
        var signals: [OpenCodeTurnSignal] = []
        if let error = info["error"] as? [String: Any], error["name"] as? String != "MessageAbortedError" {
            signals.append(.failed(Self.message(of: error)))
        }
        let completed = (info["time"] as? [String: Any])?["completed"] != nil
        if completed, !reportedUsage.contains(id) {
            reportedUsage.insert(id)
            let tokens = info["tokens"] as? [String: Any] ?? [:]
            let cache = tokens["cache"] as? [String: Any] ?? [:]
            signals.append(.usage(input: Self.int(tokens["input"]), output: Self.int(tokens["output"]),
                                  cacheRead: Self.int(cache["read"]), finish: info["finish"] as? String))
        }
        return signals
    }

    private mutating func partUpdated(_ part: [String: Any]) -> [OpenCodeTurnSignal] {
        guard let id = part["id"] as? String, let type = part["type"] as? String else { return [] }
        let messageID = part["messageID"] as? String ?? partMessages[id] ?? ""
        partTypes[id] = type
        partMessages[id] = messageID
        var signals: [OpenCodeTurnSignal] = []
        let waiting = pending.removeValue(forKey: id) ?? []
        guard type == "text", isAssistant(messageID) else { return [] }
        for delta in waiting {
            emitted[id, default: 0] += delta.text.count
            signals.append(.text(delta.text))
        }
        // A provider that doesn't stream sends the text whole: report what the deltas haven't.
        if let full = part["text"] as? String, full.count > emitted[id, default: 0] {
            let rest = String(full.dropFirst(emitted[id, default: 0]))
            emitted[id] = full.count
            signals.append(.text(rest))
        }
        return signals
    }

    /// The message of an OpenCode error object (`{name, data: {message, statusCode, responseBody}}`).
    static func message(of error: [String: Any]) -> String {
        let data = error["data"] as? [String: Any] ?? [:]
        let message = (data["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !message.isEmpty { return message }
        if let name = error["name"] as? String, !name.isEmpty { return name }
        return "OpenCode reported an error."
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        return value as? Int
    }
}

/// A per-turn reader of one server's event stream, in either API generation.
public protocol OpenCodeReading {
    var sessionID: String { get }
    mutating func read(line: String) -> [OpenCodeTurnSignal]
}

extension OpenCodeTurnReader: OpenCodeReading {}

/// Reader for OpenCode 2.x's HttpApi event stream (GET /api/event): one JSON object per
/// data: line, shaped {id, created, type, data: {...}}. The signals the session needs:
/// - session.execution.started - the turn began (used by OpenCodeSession to tell a fresh idle
///   from the idle of an earlier aborted run);
/// - session.text.delta (data.delta) - visible reply text;
/// - session.step.ended (data.finish, data.tokens) - usage for the step;
/// - session.execution.succeeded / .interrupted - the turn is over (.idle);
/// - session.execution.failed (data.error) - the turn failed;
/// - permission.asked (data.id, data.action) - a tool is waiting for an answer.
public struct OpenCodeV2TurnReader: OpenCodeReading {
    public let sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }

    public mutating func read(line: String) -> [OpenCodeTurnSignal] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return [] }
        let json = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let raw = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let type = event["type"] as? String,
              let data = event["data"] as? [String: Any] else { return [] }
        if let owner = data["sessionID"] as? String, owner != sessionID { return [] }

        switch type {
        case "session.text.delta":
            guard let delta = data["delta"] as? String, !delta.isEmpty else { return [] }
            return [.text(delta)]
        case "session.step.ended":
            let tokens = data["tokens"] as? [String: Any] ?? [:]
            let cache = tokens["cache"] as? [String: Any] ?? [:]
            return [.usage(input: Self.int(tokens["input"]), output: Self.int(tokens["output"]),
                           cacheRead: Self.int(cache["read"]), finish: data["finish"] as? String)]
        case "session.execution.succeeded", "session.execution.interrupted":
            return [.idle]
        case "session.execution.failed":
            let error = data["error"] as? [String: Any] ?? [:]
            return [.failed(Self.message(of: error))]
        case "permission.asked":
            guard let id = data["id"] as? String, !id.isEmpty else { return [] }
            return [.permissionAsked(requestID: id, permission: data["action"] as? String ?? "a tool")]
        default:
            return []
        }
    }

    /// The message of a v2 structured error ({message} or {_tag, message} shapes).
    static func message(of error: [String: Any]) -> String {
        if let message = error["message"] as? String, !message.isEmpty { return message }
        if let nested = error["data"] as? [String: Any],
           let message = nested["message"] as? String, !message.isEmpty { return message }
        if let tag = error["_tag"] as? String, !tag.isEmpty { return tag }
        return "OpenCode reported an error."
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        return value as? Int
    }
}
