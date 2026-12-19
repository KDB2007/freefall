import Foundation
import os

let openCodeLog = Logger(subsystem: "app.freefall", category: "opencode")

/// Finds the OpenCode CLI (opencode.ai) and runs `opencode serve` the way Freefall needs it:
/// - bound to 127.0.0.1 with a random password, so other apps can't use it;
/// - with its own empty config folder and OpenCode's external skills, plugins and project config off, so
///   none of the user's OpenCode setup (MCP servers, skills, plugins) slows the first step down
///   (measured: 23 s → 4 s) or ends up in the prompt; sign-ins (OpenCode's data folder) are kept;
/// - with a "freefall" agent: Freefall's system prompt, and every tool denied except `read`, which must ask
///   (`agentPermissions`); `OpenCodeSession` rejects every request, so the model only writes commands.
public enum OpenCodeCLI {
    /// The agent Freefall defines in the server's config and names in every message.
    public static let agentName = "freefall"
    /// The OpenCode provider of a model id without a provider ("deepseek-v4.1-flash-free").
    public static let defaultProvider = "opencode"

    // MARK: Locating the binary

    /// Well-known install locations, most common first (the install script, Homebrew, npm, bun, the app).
    static func candidatePaths(home: String = NSHomeDirectory()) -> [String] {
        [
            "\(home)/.opencode/bin/opencode",
            "/opt/homebrew/bin/opencode",
            "/usr/local/bin/opencode",
            "\(home)/.local/bin/opencode",
            "\(home)/.npm-global/bin/opencode",
            "\(home)/.bun/bin/opencode",
            "/Applications/OpenCode.app/Contents/MacOS/opencode-cli",
        ] + ClaudeCLI.nvmCandidates(home: home).map { ($0 as NSString).deletingLastPathComponent + "/opencode" }
    }

    /// The `opencode` binary: a well-known install, else (off the main thread) a login shell's PATH.
    public static func locate() -> String? {
        if let found = candidatePaths().first(where: ClaudeCLI.isExecutableFile) { return found }
        guard !Thread.isMainThread else { return nil }
        let env = ClaudeLaunchConfig.sanitizedEnvironment(ProcessInfo.processInfo.environment)
        guard let output = ClaudeProcessRunner.run("/bin/zsh", ["-lc", "command -v opencode"], environment: env, timeout: 3),
              !output.timedOut, output.status == 0 else { return nil }
        return output.stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") && ClaudeCLI.isExecutableFile($0) }
    }

    /// `locate()` off the main thread.
    public static func resolve() async -> String? {
        await Task.detached(priority: .userInitiated) { locate() }.value
    }

    /// The major version of an OpenCode binary ("opencode v2.5.1" → 2), or nil if unknown.
    /// Freefall speaks both APIs: 1.x classic routes (`--pure`) and 2.x HttpApi under `/api`
    /// (which rejects `--pure` and reads its config from a file instead).
    public static func majorVersion(of executable: String) async -> Int? {
        let output = await Task.detached(priority: .userInitiated) {
            ClaudeProcessRunner.run(executable, ["--version"], timeout: 10)
        }.value
        guard let output, !output.timedOut, output.status == 0 else { return nil }
        return parseMajorVersion(output.stdout)
    }

    static func parseMajorVersion(_ text: String) -> Int? {
        for token in text.split(whereSeparator: { !$0.isNumber && $0 != "." }) {
            let head = token.split(separator: ".").first.map(String.init) ?? ""
            if let major = Int(head) { return major }
        }
        return nil
    }

    // MARK: Model ids

    /// "deepseek-v4.1-flash-free" → ("opencode", "deepseek-v4.1-flash-free");
    /// "github-copilot/gpt-5.4-mini" → ("github-copilot", "gpt-5.4-mini"); "opencode/x" → ("opencode", "x").
    public static func split(model: String) -> (providerID: String, modelID: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else { return (defaultProvider, trimmed) }
        return (String(trimmed[..<slash]), String(trimmed[trimmed.index(after: slash)...]))
    }

    // MARK: Launch settings

    /// Where Freefall keeps OpenCode's working folder, config folder and server pid.
    public static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Freefall/OpenCode", isDirectory: true)
    }

    /// The agent's prompt: Freefall's system prompt plus the example exchange (OpenCode keeps the
    /// conversation itself, so the example can't be sent as earlier messages).
    public static func agentPrompt(systemPrompt: String, exampleUser: String, exampleReply: String) -> String {
        let noTools = "\n\nYou have no tools here, and any working directory or environment details you are shown are "
            + "not part of the task: never read files or call a tool. Write every command as a plain line of text."
        guard !exampleUser.isEmpty, !exampleReply.isEmpty else { return systemPrompt + noTools }
        return systemPrompt + noTools + "\n\n# Example\nThis message:\n\(exampleUser)\n\nis answered with exactly:\n\(exampleReply)"
    }

    /// The "freefall" agent's permissions: every tool denied except `read`, which must ask, and Freefall
    /// rejects every request (`OpenCodeSession`), so no tool ever runs.
    ///
    /// Why not deny everything: OpenCode's free models answer a request that offers the model no tools with
    /// "Free usage exceeded" (seen with OpenCode 1.18 and deepseek-v4.1-flash-free; turning every tool off
    /// with `tools` or `permission` both did it). One tool that has to ask is accepted and costs about
    /// 800 input tokens. Keys are serialized sorted, so "*" comes before "read" and the later, more specific
    /// rule wins.
    public static let agentPermissions: [String: String] = ["*": "deny", "read": "ask"]

    /// `OPENCODE_CONFIG_CONTENT`: the "freefall" agent (prompt, `agentPermissions`), no sharing, no updates.
    public static func configContent(agentPrompt: String,
                                     environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var config: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "autoupdate": false,
            "share": "disabled",
            "agent": [
                agentName: [
                    "mode": "primary",
                    "description": "Freefall: controls the Mac with line commands",
                    "prompt": agentPrompt,
                    "permission": agentPermissions,
                ] as [String: Any],
            ],
        ]
        #if DEBUG
        // Debug builds only: other agent permissions, to compare which tool the free models accept and the
        // model leaves alone. Only "ask" and "deny" are taken: an "allow" rule would run its tool without asking.
        if let raw = environment["FREEFALL_OPENCODE_PERMISSIONS"], let data = raw.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
           case let permissions = parsed.filter({ $0.value == "ask" || $0.value == "deny" }), !permissions.isEmpty,
           var agents = config["agent"] as? [String: Any], var agent = agents[agentName] as? [String: Any] {
            agent["permission"] = permissions
            agents[agentName] = agent
            config["agent"] = agents
        }
        // Debug builds only: extra top-level config (e.g. a provider key for tests), never the agent.
        if let extra = environment["FREEFALL_OPENCODE_EXTRA_CONFIG"], let data = extra.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (key, value) in object where key != "agent" { config[key] = value }
        }
        #endif
        let data = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The server's environment: the user's (minus parent-session variables), its own config folder, the
    /// switches that keep the user's OpenCode setup out, the password and the config.
    public static func environment(base: [String: String], configHome: URL, password: String,
                                   configContent: String) -> [String: String] {
        var env = ClaudeLaunchConfig.sanitizedEnvironment(base)
        for key in env.keys where key.hasPrefix("OPENCODE_") { env.removeValue(forKey: key) }
        env["XDG_CONFIG_HOME"] = configHome.path
        env["OPENCODE_CONFIG_CONTENT"] = configContent
        env["OPENCODE_SERVER_PASSWORD"] = password
        for flag in ["OPENCODE_DISABLE_CLAUDE_CODE", "OPENCODE_DISABLE_EXTERNAL_SKILLS", "OPENCODE_DISABLE_DEFAULT_PLUGINS",
                     "OPENCODE_DISABLE_PROJECT_CONFIG", "OPENCODE_DISABLE_LSP_DOWNLOAD", "OPENCODE_DISABLE_AUTOUPDATE",
                     "OPENCODE_DISABLE_SHARE"] {
            env[flag] = "1"
        }
        return env
    }

    /// "opencode server listening on http://127.0.0.1:52811" → that URL (loopback only).
    public static func listeningURL(in line: String) -> URL? {
        guard let range = line.range(of: "http://") else { return nil }
        let candidate = line[range.lowerBound...].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard let url = URL(string: candidate), let host = url.host,
              host == "127.0.0.1" || host == "localhost", url.port != nil else { return nil }
        return url
    }

    static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return UUID().uuidString + UUID().uuidString
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Models

    /// The models OpenCode offers (`opencode models`), as Freefall model names: OpenCode's own without
    /// their provider ("deepseek-v4.1-flash-free"), free ones first, then other signed-in providers'
    /// as "<provider>/<model>".
    public static func listModels() async throws -> [String] {
        guard let executable = await resolve() else { throw OpenCodeError.notInstalled }
        let support = supportDirectory()
        try? FileManager.default.createDirectory(at: support.appendingPathComponent("config"), withIntermediateDirectories: true)
        let env = environment(base: ProcessInfo.processInfo.environment, configHome: support.appendingPathComponent("config"),
                              password: randomPassword(), configContent: configContent(agentPrompt: ""))
        let output = await Task.detached(priority: .userInitiated) {
            ClaudeProcessRunner.run(executable, ["models"], environment: env, workingDirectory: NSHomeDirectory(), timeout: 30)
        }.value
        guard let output, !output.timedOut, output.status == 0 else {
            throw OpenCodeError.failed("Couldn't list OpenCode's models. Run `opencode models` in Terminal to check OpenCode.")
        }
        return parseModelList(output.stdout)
    }

    static func parseModelList(_ text: String) -> [String] {
        let ids = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("/") && !$0.contains(" ") }
        let own = ids.filter { $0.hasPrefix(defaultProvider + "/") }.map { String($0.dropFirst(defaultProvider.count + 1)) }
        let free = own.filter { $0.hasSuffix("-free") }
        let paid = own.filter { !$0.hasSuffix("-free") }
        let others = ids.filter { !$0.hasPrefix(defaultProvider + "/") }
        return free + paid + others
    }
}

public enum OpenCodeError: Error, LocalizedError, Equatable, Sendable {
    case notInstalled
    case launchFailed(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "OpenCode isn't installed. Install it from opencode.ai (curl -fsSL https://opencode.ai/install | bash), then try again."
        case let .launchFailed(detail):
            return "OpenCode didn't start\(detail.isEmpty ? "" : ": \(detail)"). Run `opencode serve` in Terminal to see why."
        case let .failed(message):
            return message
        }
    }
}

/// One `opencode serve` process. Started with `launch`, which returns once the server listens; the pid is
/// written to a file so a server left behind by a crash is stopped at the next launch.
final class OpenCodeServerProcess: @unchecked Sendable {
    let url: URL
    let password: String
    let agentPrompt: String
    /// API generation of this server (1 = classic routes, 2 = HttpApi under /api).
    let majorVersion: Int
    private let process: Process
    /// The shared pid file, only for the app's own server. Helper sessions (the smoke test,
    /// Settings' connection test, debug modes) pass nil so they never kill the app's server.
    private let pidFile: URL?
    private let stderrTail = OSAllocatedUnfairLock(initialState: "")

    private init(url: URL, password: String, agentPrompt: String, majorVersion: Int, process: Process, pidFile: URL?) {
        self.url = url
        self.password = password
        self.agentPrompt = agentPrompt
        self.majorVersion = majorVersion
        self.process = process
        self.pidFile = pidFile
    }

    var isRunning: Bool { process.isRunning }

    var authorization: String {
        "Basic " + Data("opencode:\(password)".utf8).base64EncodedString()
    }

    static func launch(executable: String, majorVersion: Int = 1, agentPrompt: String,
                       sharedPidFile: Bool = true,
                       onExit: @escaping @Sendable (String) -> Void) async throws -> OpenCodeServerProcess {
        let support = OpenCodeCLI.supportDirectory()
        let workDir = support.appendingPathComponent("workdir", isDirectory: true)
        let configHome = support.appendingPathComponent("config", isDirectory: true)
        let pidFile: URL? = sharedPidFile ? support.appendingPathComponent("server.pid") : nil
        for dir in [workDir, configHome] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        if majorVersion >= 2 {
            // 2.x ignores OPENCODE_CONFIG_CONTENT agents; it reads the config file instead.
            // Same agent definition, written into Freefall's own config folder.
            let agentDir = configHome.appendingPathComponent("opencode", isDirectory: true)
            try? FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
            try? OpenCodeCLI.configContent(agentPrompt: agentPrompt)
                .write(to: agentDir.appendingPathComponent("opencode.json"), atomically: true, encoding: .utf8)
        }
        if let pidFile { stopLeftover(pidFile: pidFile) }

        let password = OpenCodeCLI.randomPassword()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        // 2.x rejects 1.x-only flags (--pure); the rest of the launch is the same.
        process.arguments = majorVersion >= 2
            ? ["serve", "--hostname", "127.0.0.1", "--port", "0"]
            : ["serve", "--hostname", "127.0.0.1", "--port", "0", "--pure"]
        process.currentDirectoryURL = workDir
        process.environment = OpenCodeCLI.environment(base: ProcessInfo.processInfo.environment, configHome: configHome,
                                                      password: password,
                                                      configContent: OpenCodeCLI.configContent(agentPrompt: agentPrompt))
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr

        let found = OSAllocatedUnfairLock<CheckedContinuation<URL, Error>?>(initialState: nil)
        let tail = OSAllocatedUnfairLock(initialState: "")
        @Sendable func resume(_ result: Result<URL, Error>) {
            found.withLock { continuation in
                continuation?.resume(with: result)
                continuation = nil
            }
        }

        let url: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                found.withLock { $0 = continuation }
                process.terminationHandler = { proc in
                    let detail = tail.withLock { $0 }
                    resume(.failure(OpenCodeError.launchFailed(lastLine(of: detail))))
                    onExit(detail)
                    _ = proc
                }
                DispatchQueue.global(qos: .utility).async {
                    var buffer = ""
                    ClaudePipeReading.readUntilEOF(stdout.fileHandleForReading) { chunk in
                        buffer += String(decoding: chunk, as: UTF8.self)
                        while let newline = buffer.firstIndex(of: "\n") {
                            let line = String(buffer[..<newline])
                            buffer.removeSubrange(...newline)
                            if let url = OpenCodeCLI.listeningURL(in: line) { resume(.success(url)) }
                        }
                        if let url = OpenCodeCLI.listeningURL(in: buffer) { resume(.success(url)) }
                    }
                }
                DispatchQueue.global(qos: .utility).async {
                    ClaudePipeReading.readUntilEOF(stderr.fileHandleForReading) { chunk in
                        let text = String(decoding: chunk, as: UTF8.self)
                        tail.withLock { $0 = String(($0 + text).suffix(2000)) }
                    }
                }
                do {
                    try process.run()
                } catch {
                    resume(.failure(OpenCodeError.launchFailed(error.localizedDescription)))
                    return
                }
                if let pidFile {
                    try? "\(process.processIdentifier)".write(to: pidFile, atomically: true, encoding: .utf8)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                    resume(.failure(OpenCodeError.launchFailed("it didn't report a port within 20 seconds")))
                }
            }
        } onCancel: {
            resume(.failure(CancellationError()))
        }
        let server = OpenCodeServerProcess(url: url, password: password, agentPrompt: agentPrompt, majorVersion: majorVersion, process: process, pidFile: pidFile)
        return server
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(pid, SIGKILL) }
        }
        if let pidFile { try? FileManager.default.removeItem(at: pidFile) }
    }

    /// Stops a server a previous Freefall run left behind (crash, force quit), if the pid still is one.
    private static func stopLeftover(pidFile: URL) {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        try? FileManager.default.removeItem(at: pidFile)
        guard let output = ClaudeProcessRunner.run("/bin/ps", ["-p", "\(pid)", "-o", "command="], timeout: 2),
              output.stdout.contains("opencode"), output.stdout.contains("serve") else { return }
        kill(pid, SIGTERM)
    }

    private static func lastLine(of text: String) -> String {
        text.split(whereSeparator: \.isNewline).last.map { String($0.prefix(200)) } ?? ""
    }
}
