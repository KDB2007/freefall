# Contributing to Freefall

Thanks for helping. Bug reports, provider fixes, documentation and code are all welcome. By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

For security problems, don't open a public issue; see [SECURITY.md](SECURITY.md).

## Setup

You need macOS 14 or later and Xcode 15.3 or later, with Swift 5.10 or newer (or the matching command line tools, `xcode-select --install`). Older Xcode 15 releases ship Swift 5.9, which can't compile the `nonisolated(unsafe)` stored properties the app uses. There are no third-party dependencies.

```sh
git clone <your fork> Freefall
cd Freefall
swift build
swift test
```

To run the app itself:

```sh
scripts/run.sh          # build, sign, quit any running copy, open build/Freefall.app
```

Sign the app with a development certificate so macOS keeps Accessibility and Screen Recording permissions across rebuilds. In Xcode, open Settings > Accounts, add your Apple ID, and click Manage Certificates > + > Apple Development. Then list identities with `security find-identity -v -p codesigning` and build with:

```sh
CODESIGN_IDENTITY="Apple Development: Your Name (TEAMID)" scripts/run.sh
```

An ad hoc signature (the fallback when no certificate is set or found) still builds and runs, but macOS asks for those permissions again after every rebuild.

## Where things live

- `Sources/FreefallCore`: pure logic, no AppKit. The agent loop, the action language, the risk gate, the system prompt, observation formatting and the model backends (Claude Code CLI and HTTP). Everything here should be unit-testable.
- `Sources/Freefall`: the macOS app. Perception (accessibility, screenshots), actuation (mouse, keyboard, apps), UI, voice, Keychain and wiring.
- `Tests/FreefallCoreTests`: unit tests for FreefallCore.
- `docs/ARCHITECTURE.md` explains how the pieces fit; `docs/PROVIDERS.md` covers providers and how to add one.

If logic can live in FreefallCore behind a protocol, put it there so it can be tested.

## Code style

Match the code around you. In particular:

- Swift 5.10 (Xcode 15.3 or later), macOS 14 APIs, no third-party packages.
- Doc comments (`///`) on types and on anything non-obvious. Explain why, not what.
- Small, focused helpers over long functions.
- No force unwraps of runtime data (network responses, accessibility values, user input, settings). Force-unwrapping a literal URL in a preset is fine.
- UI-facing and agent-loop code runs on the main actor; slow work (accessibility IPC, encoding, network) runs off it.
- User-facing messages are short, plain English, and say what to do next.
- Never print, log or persist an API key, and never put one in an error message, a test or a fixture. `HTTPModelConfig` redacts its key in descriptions; keep it that way.

## Tests

```sh
swift test                                   # everything
swift test --filter HTTPModelSessionTests    # one test class
swift test --filter ActionParserTests/testClick
```

The test suite needs no network, no API keys and no Claude Code install:

- **HTTP providers** are tested against `StubServer` and `StubURLProtocol` in `Tests/FreefallCoreTests/HTTPModelSessionTests.swift` (Anthropic and Ollama format). OpenAI-format requests and the preset tests (headers, auth, text-only models) are in `Tests/FreefallCoreTests/HTTPModelOpenAITests.swift`. A test creates a stub, registers a response (a status, headers and a streamed body, split into chunks if you like), builds an `HTTPModelSession` with the stub's `URLSession`, and then asserts on the recorded requests (URL, headers, JSON body) and on the events the session delivered. Use this to cover a new provider's request format, auth header, streaming format and error bodies. Copy the shape of a real response from the provider's documentation and replace any identifiers; never record real keys.
- **Claude Code** is tested against `Tests/FreefallCoreTests/Fixtures/fake-claude.py`, a scripted stand-in for the CLI (see the comment at the top of that file for its magic words).
- **The agent loop** is tested with the mocks in `AgentControllerMocks.swift`.

Add or update tests for every behavior change in FreefallCore. App-side changes (perception, actuation, UI) are hard to unit-test; describe how you tested them by hand in the pull request.

## Testing with real providers

Tests must never call real APIs. To try a provider by hand, use the app or the debug modes. Keys come from the Keychain (save them in Settings) or from `FREEFALL_<PRESET>_API_KEY` for one process (preset id in capitals, `-` replaced by `_`, for example `FREEFALL_CUSTOM_OPENAI_API_KEY`). Model ids are `haiku`, `sonnet`, `opus` or `<provider id>/<model>`. `--dry-run`, `--run-task` and `--bench` without a list use the model selected in Settings unless you pass `--model <id>`; `--base-url <url>` points an API model at another server for that run and sends the provider's key there.

```sh
swift run Freefall --version

# Latency on a canned screen, nothing on your Mac is touched.
FREEFALL_DEEPSEEK_API_KEY=... swift run Freefall --bench deepseek/deepseek-flash
swift run Freefall --bench haiku          # Claude Code, uses your subscription

# The models a provider offers (the list behind Refresh models).
swift run Freefall --list-models openrouter

# One real turn against your actual screen; commands are printed, not run.
swift run Freefall --dry-run "open a new Safari tab" --model deepseek/deepseek-flash

# One real task end to end. This really clicks and types on your Mac. Confirmations are
# always declined and the run stops after 120 s (exit 0 finished, 1 error, 2 bad arguments, 3 timeout).
swift run Freefall --run-task "open Calculator" --model ollama/qwen3.6:27b-q4_K_M

# What the model sees for the frontmost app.
swift run Freefall --dump-screen

# Images of the command bar, Settings (API, custom, local, Claude Code) and onboarding,
# saved to <prefix>-<state>.png with throwaway settings and no Keychain access.
swift run Freefall --panel-snapshot /tmp/freefall-panel
```

`--dry-run`, `--run-task` and `--dump-screen` read the screen, so the process running them (your terminal, with `swift run`) needs the Accessibility permission; `--run-task` also needs it to click and type. Keep keys out of shared shell history and out of commits; `.env` and `*.key` files are git-ignored.

When you report latency, include the model id, the provider, your network and the `--bench` table.

## Pull requests

1. Open an issue first for large changes or new backends, so we can agree on the approach.
2. Keep pull requests focused: one fix or feature each.
3. Fill in the pull request template.

Checklist:

- [ ] `swift build` succeeds with no new warnings.
- [ ] `swift test` passes.
- [ ] New FreefallCore behavior has tests; tests make no network calls and contain no real keys.
- [ ] No API key, token or personal data is printed, logged, committed or included in screenshots.
- [ ] Safety behavior (confirmations, risk gate, password fields) is unchanged, or the change is explained.
- [ ] README, `docs/` and `CHANGELOG.md` are updated if users or contributors would notice the change.
- [ ] App-side changes were tried in the running app; the PR says how.

## Releases

The version lives in three places: `scripts/build_app.sh` (`VERSION`), `Sources/Freefall/App/main.swift` (what `--version` prints) and `CHANGELOG.md`. Bump all three. Maintainers tag releases as `vX.Y.Z`.

The OpenRouter preset sends `HTTP-Referer: https://github.com/kendrekaran/freefall` (`Sources/FreefallCore/HTTPModelConfig.swift`, asserted in `HTTPModelOpenAITests.swift`). If the repository lives at another URL, change the header and its tests to match before a release.
