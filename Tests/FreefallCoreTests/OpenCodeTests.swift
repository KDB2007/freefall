import XCTest
@testable import FreefallCore

final class OpenCodeTests: XCTestCase {
    private let sid = "ses_abc"

    private func line(_ type: String, _ properties: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["id": "evt_1", "type": type, "properties": properties])
        return "data: " + String(decoding: data, as: UTF8.self)
    }

    private func text(_ signals: [OpenCodeTurnSignal]) -> String {
        signals.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
    }

    /// The sequence OpenCode 1.18 sent for "Open Calculator" (recorded, trimmed): the user's message, a
    /// reasoning part with deltas, then the reply's text part, then idle.
    func testReplyTextSkipsUserMessageAndReasoning() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        var all: [OpenCodeTurnSignal] = []
        let lines = [
            line("server.connected", [:]),
            line("message.updated", ["sessionID": sid, "info": ["id": "msg_u", "role": "user", "sessionID": sid]]),
            line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "prt_u", "type": "text", "messageID": "msg_u", "text": "<user>Open Calculator</user>"]]),
            line("session.status", ["sessionID": sid, "status": ["type": "busy"]]),
            line("message.updated", ["sessionID": sid, "info": ["id": "msg_a", "role": "assistant", "sessionID": sid]]),
            line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "prt_r", "type": "reasoning", "messageID": "msg_a", "text": ""]]),
            line("message.part.delta", ["sessionID": sid, "messageID": "msg_a", "partID": "prt_r", "field": "text", "delta": "The user wants"]),
            line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "prt_t", "type": "text", "messageID": "msg_a", "text": ""]]),
            line("message.part.delta", ["sessionID": sid, "messageID": "msg_a", "partID": "prt_t", "field": "text", "delta": "open Calculator"]),
            line("message.updated", ["sessionID": sid, "info": ["id": "msg_a", "role": "assistant", "sessionID": sid, "finish": "stop",
                                                                "time": ["created": 1, "completed": 2],
                                                                "tokens": ["input": 185, "output": 3, "cache": ["read": 0, "write": 0]]]]),
            line("session.status", ["sessionID": sid, "status": ["type": "idle"]]),
        ]
        for l in lines { all += reader.read(line: l) }
        XCTAssertEqual(text(all), "open Calculator")
        XCTAssertTrue(all.contains(.usage(input: 185, output: 3, cacheRead: 0, finish: "stop")))
        XCTAssertEqual(all.last, .idle)
    }

    func testOtherSessionsAreIgnored() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        XCTAssertEqual(reader.read(line: line("session.status", ["sessionID": "ses_other", "status": ["type": "idle"]])), [])
        XCTAssertEqual(reader.read(line: line("message.part.delta", ["sessionID": "ses_other", "messageID": "m", "partID": "p", "field": "text", "delta": "x"])), [])
        XCTAssertEqual(reader.read(line: ": comment"), [])
        XCTAssertEqual(reader.read(line: "data: not json"), [])
    }

    func testDeltaBeforeItsPartIsHeldUntilThePartIsKnown() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        XCTAssertEqual(reader.read(line: line("message.part.delta", ["sessionID": sid, "messageID": "msg_a", "partID": "prt_t", "field": "text", "delta": "key "])), [])
        let signals = reader.read(line: line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "prt_t", "type": "text", "messageID": "msg_a", "text": "key "]]))
        XCTAssertEqual(text(signals), "key ")
        // A held delta of a reasoning part is dropped.
        _ = reader.read(line: line("message.part.delta", ["sessionID": sid, "messageID": "msg_a", "partID": "prt_r", "field": "text", "delta": "thinking"]))
        XCTAssertEqual(reader.read(line: line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "prt_r", "type": "reasoning", "messageID": "msg_a"]])), [])
    }

    func testTextThatArrivesWholeIsReportedOnce() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        _ = reader.read(line: line("message.updated", ["sessionID": sid, "info": ["id": "msg_a", "role": "assistant"]]))
        let first = reader.read(line: line("message.part.updated", ["sessionID": sid, "time": 1, "part": ["id": "p", "type": "text", "messageID": "msg_a", "text": "click #3\n"]]))
        XCTAssertEqual(text(first), "click #3\n")
        let again = reader.read(line: line("message.part.updated", ["sessionID": sid, "time": 2, "part": ["id": "p", "type": "text", "messageID": "msg_a", "text": "click #3\nlook"]]))
        XCTAssertEqual(text(again), "look")
    }

    func testErrorsAndRetries() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        let retry = reader.read(line: line("session.status", ["sessionID": sid, "status": ["type": "retry", "attempt": 1, "message": "Free usage exceeded, subscribe to Go", "next": 1]]))
        XCTAssertEqual(retry, [.retrying("Free usage exceeded, subscribe to Go")])
        let failed = reader.read(line: line("session.error", ["sessionID": sid, "error": ["name": "APIError", "data": ["message": "invalid api key", "statusCode": 401]]]))
        XCTAssertEqual(failed, [.failed("invalid api key")])
        XCTAssertEqual(reader.read(line: line("session.error", ["sessionID": sid, "error": ["name": "MessageAbortedError", "data": [:]]])), [])
        let messageError = reader.read(line: line("message.updated", ["sessionID": sid, "info": ["id": "m", "role": "assistant", "error": ["name": "ProviderAuthError", "data": ["message": "sign in"]]]]))
        XCTAssertEqual(messageError.first, .failed("sign in"))
    }

    func testUserMessages() {
        XCTAssertTrue(OpenCodeSession.userMessage("Free usage exceeded, subscribe to Go").contains("free usage limit"))
        XCTAssertTrue(OpenCodeSession.userMessage("Free usage limit reached. Free models work in OpenCode").contains("Try again later"))
        XCTAssertEqual(OpenCodeSession.userMessage("invalid api key"), "OpenCode: invalid api key")
        XCTAssertEqual(OpenCodeSession.userMessage("OpenCode is busy"), "OpenCode is busy")
    }

    func testModelSplitAndListParsing() {
        XCTAssertTrue(OpenCodeCLI.split(model: "deepseek-v4.1-flash-free") == ("opencode", "deepseek-v4.1-flash-free"))
        XCTAssertTrue(OpenCodeCLI.split(model: "github-copilot/gpt-5.4-mini") == ("github-copilot", "gpt-5.4-mini"))
        XCTAssertTrue(OpenCodeCLI.split(model: " opencode/big-pickle ") == ("opencode", "big-pickle"))
        let list = "opencode/gpt-5.4\nopencode/deepseek-v4.1-flash-free\nminimax/DeepSeek-Flash\nnot a model\n"
        XCTAssertEqual(OpenCodeCLI.parseModelList(list), ["deepseek-v4.1-flash-free", "gpt-5.4", "minimax/DeepSeek-Flash"])
    }

    func testListeningURLIsLoopbackOnly() {
        XCTAssertEqual(OpenCodeCLI.listeningURL(in: "opencode server listening on http://127.0.0.1:52811")?.port, 52811)
        XCTAssertNil(OpenCodeCLI.listeningURL(in: "opencode server listening on http://10.0.0.5:52811"))
        XCTAssertNil(OpenCodeCLI.listeningURL(in: "Warning: OPENCODE_SERVER_PASSWORD is not set"))
    }

    func testServerEnvironmentKeepsUserSetupOut() {
        let env = OpenCodeCLI.environment(base: ["HOME": "/Users/x", "PATH": "/usr/bin", "OPENCODE_CONFIG": "/Users/x/oc.json",
                                                 "OPENCODE_SERVER_PASSWORD": "old"],
                                          configHome: URL(fileURLWithPath: "/tmp/ff/config"), password: "pw", configContent: "{}")
        XCTAssertEqual(env["XDG_CONFIG_HOME"], "/tmp/ff/config")
        XCTAssertEqual(env["OPENCODE_SERVER_PASSWORD"], "pw")
        XCTAssertNil(env["OPENCODE_CONFIG"])
        XCTAssertEqual(env["OPENCODE_DISABLE_EXTERNAL_SKILLS"], "1")
        XCTAssertEqual(env["OPENCODE_DISABLE_PROJECT_CONFIG"], "1")
    }

    func testAgentConfigOnlyOffersReadAndItMustAsk() throws {
        let json = OpenCodeCLI.configContent(agentPrompt: "PROMPT", environment: [:])
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let agent = try XCTUnwrap((object["agent"] as? [String: Any])?["freefall"] as? [String: Any])
        XCTAssertEqual(agent["prompt"] as? String, "PROMPT")
        XCTAssertNil(agent["tools"], "tools are set through permissions only")
        XCTAssertEqual(agent["permission"] as? [String: String], ["*": "deny", "read": "ask"])
        // OpenCode applies the last matching rule: "*" must come first so `read` asks instead of being denied.
        let star = try XCTUnwrap(json.range(of: #""*":"deny""#)), read = try XCTUnwrap(json.range(of: #""read":"ask""#))
        XCTAssertLessThan(star.lowerBound, read.lowerBound)
        XCTAssertFalse(agent.values.contains { "\($0)".contains("allow") }, "nothing may run without an answer")
        XCTAssertEqual(object["share"] as? String, "disabled")
        let prompt = OpenCodeCLI.agentPrompt(systemPrompt: "S", exampleUser: "U", exampleReply: "R")
        XCTAssertTrue(prompt.hasPrefix("S") && prompt.contains("U") && prompt.hasSuffix("R"))
        XCTAssertTrue(prompt.contains("never read files or call a tool"))
        XCTAssertTrue(OpenCodeCLI.agentPrompt(systemPrompt: "S", exampleUser: "", exampleReply: "").contains("never read files"))
    }

    func testDebugPermissionOverrideOnlyChangesPermissions() throws {
        let json = OpenCodeCLI.configContent(agentPrompt: "P", environment: ["FREEFALL_OPENCODE_PERMISSIONS": #"{"*":"deny","glob":"ask"}"#])
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let agent = try XCTUnwrap((object["agent"] as? [String: Any])?["freefall"] as? [String: Any])
        XCTAssertEqual(agent["permission"] as? [String: String], ["*": "deny", "glob": "ask"])
        XCTAssertEqual(agent["prompt"] as? String, "P")
    }

    func testToolCallPlaceholderIsInvalidNotProse() {
        let placeholder = OpenCodeSession.toolCallPlaceholder("read")
        XCTAssertTrue(placeholder.hasSuffix("\n"))
        guard case .invalid = ActionParser.parse(line: placeholder.trimmingCharacters(in: .newlines)) else {
            return XCTFail("a prose result would end the task with this line shown to the user")
        }
    }

    func testDebugPermissionOverrideNeverAllows() throws {
        let json = OpenCodeCLI.configContent(agentPrompt: "P", environment: ["FREEFALL_OPENCODE_PERMISSIONS": #"{"*":"deny","bash":"allow","read":"ask"}"#])
        XCTAssertFalse(json.contains("allow"))
        XCTAssertTrue(json.contains(#""read":"ask""#))
    }

    func testPermissionRequestsAreReportedForThisSessionOnly() {
        var reader = OpenCodeTurnReader(sessionID: sid)
        let asked = line("permission.asked", ["id": "per_1", "sessionID": sid, "permission": "read",
                                              "patterns": ["Users/x/workdir"], "always": ["*"], "metadata": [:]])
        XCTAssertEqual(reader.read(line: asked), [.permissionAsked(requestID: "per_1", permission: "read")])
        let v2 = line("permission.v2.asked", ["id": "per_2", "sessionID": sid, "action": "bash", "resources": ["ls"]])
        XCTAssertEqual(reader.read(line: v2), [.permissionAsked(requestID: "per_2", permission: "bash")])
        XCTAssertEqual(reader.read(line: line("permission.asked", ["id": "per_3", "sessionID": "ses_other", "permission": "read"])), [])
        XCTAssertEqual(reader.read(line: line("permission.asked", ["sessionID": sid, "permission": "read"])), [], "no id, nothing to answer")
        XCTAssertEqual(reader.read(line: line("permission.replied", ["sessionID": sid, "requestID": "per_1", "reply": "reject"])), [])
    }

    func testPresetNeedsNoKey() {
        let preset = ModelPreset.opencode
        XCTAssertEqual(preset.backend, .openCode)
        XCTAssertFalse(preset.makeConfig(model: preset.defaultModel, systemPrompt: "").requiresAPIKey)
        XCTAssertEqual(ModelPreset.preset(id: "opencode"), preset)
    }

    // MARK: OpenCode 2.x (HttpApi under /api)

    private func v2line(_ type: String, _ data: [String: Any]) -> String {
        let event: [String: Any] = ["id": "evt_1", "created": 1, "type": type, "data": data]
        let raw = try! JSONSerialization.data(withJSONObject: event)
        return "data: " + String(decoding: raw, as: UTF8.self)
    }

    func testV2ReaderTextUsageIdleAndErrors() {
        var reader = OpenCodeV2TurnReader(sessionID: sid)
        XCTAssertEqual(reader.read(line: v2line("session.text.delta", ["sessionID": sid, "delta": "open "])), [.text("open ")])
        XCTAssertEqual(reader.read(line: v2line("session.step.ended", ["sessionID": sid, "finish": "stop",
                                                                        "tokens": ["input": 10, "output": 2, "cache": ["read": 3]]])),
                       [.usage(input: 10, output: 2, cacheRead: 3, finish: "stop")])
        XCTAssertEqual(reader.read(line: v2line("session.execution.failed", ["sessionID": sid,
                                                                              "error": ["_tag": "RateLimit", "message": "slow down"]])),
                       [.failed("slow down")])
        XCTAssertEqual(reader.read(line: v2line("session.execution.succeeded", ["sessionID": sid])), [.idle])
        XCTAssertEqual(reader.read(line: v2line("session.execution.interrupted", ["sessionID": sid])), [.idle])
        XCTAssertEqual(reader.read(line: v2line("permission.asked", ["sessionID": sid, "id": "per_1", "action": "bash"])),
                       [.permissionAsked(requestID: "per_1", permission: "bash")])
        // The session tracks `session.execution.started` itself to tell a fresh idle from an old one.
        XCTAssertEqual(reader.read(line: v2line("session.execution.started", ["sessionID": sid])), [])
        XCTAssertEqual(reader.read(line: v2line("session.text.delta", ["sessionID": "ses_other", "delta": "x"])), [])
        XCTAssertEqual(reader.read(line: v2line("session.text.delta", ["sessionID": sid])), [], "no delta text")
        XCTAssertEqual(reader.read(line: ": comment"), [])
        XCTAssertEqual(reader.read(line: "data: not json"), [])
    }

    func testMajorVersionParsing() {
        XCTAssertEqual(OpenCodeCLI.parseMajorVersion("opencode v2.5.1"), 2)
        XCTAssertEqual(OpenCodeCLI.parseMajorVersion("opencode 1.18.0"), 1)
        XCTAssertNil(OpenCodeCLI.parseMajorVersion("opencode unknown"))
    }

    // MARK: DeepSeek tool-call markup

    func testToolCallMarkupIsTurnedIntoCommands() {
        // Lines DeepSeek V4.1 Flash wrote through OpenCode (recorded).
        XCTAssertEqual(ActionParser.parse(line: "<｜DSML｜ invoke name=\"click #15</｜DSML｜ parameter>"),
                       ActionParser.parse(line: "click #15"))
        XCTAssertEqual(ActionParser.parse(line: "<｜DSML｜ invoke name=\"key cmd+t</｜DSML｜ parameter>"),
                       ActionParser.parse(line: "key cmd+t"))
        XCTAssertEqual(ActionParser.parse(line: "<｜DSML｜ invoke name=\"type \"weather in Paris\"\">"),
                       ActionParser.parse(line: "type \"weather in Paris\""))
        for markup in ["<｜DSML｜ calls>", "</｜DSML｜ invoke>", "</｜DSML｜ calls>",
                       "<｜DSML｜ parameter name=\"tool_calls\" string=\"false\">[{\"recipi"] {
            XCTAssertNil(ActionParser.parse(line: markup), markup)
        }
        // Ordinary lines are untouched.
        XCTAssertNil(ActionParser.toolCallMarkup("type \"a < b\""))
    }
}
