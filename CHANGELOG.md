# Changelog

All notable changes to Freefall are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## Unreleased

### Added

- OpenCode provider: free models such as DeepSeek V4.1 Flash with no API key, through a local `opencode serve` process with an isolated agent: its one tool, `read`, must ask, and Freefall rejects every request (OpenCode's free models refuse requests that offer no tools). Signed-in OpenCode providers (`github-copilot/<model>`) work too.
- Commands written as DeepSeek tool-call markup are read and run.
- Instant commands: "open Safari", "go to github.com", "new tab", "scroll down" and similar requests run without a model call (Settings > Run simple requests instantly).
- App notes: tips for common apps in what the model sees, plus your own in `AppNotes.json`.
- Progress checks: the model is told when its commands changed nothing, and a task that repeats the same commands without effect stops.
- Settings has a Done button, and Escape closes it.
- A redesigned command bar. At rest it is a small "Ask Freefall" capsule at the top of the screen with a microphone button; it grows downward for typing, voice, work in progress, steering, confirmations, errors and the conversation. It follows the system's light or dark appearance and respects Reduce Motion.
- The bar can be dragged to the left, center or right of the top of the screen, and remembers where it was put.
- A red Stop button and the elapsed time while a task runs. The first Escape in the bar shows "Esc again to stop".
- A Stop Task item in the menu-bar menu, and a menu-bar icon that changes to a pointer with motion lines while a task runs.
- ⌘D in the command bar switches between voice and typing, keeping what was typed.
- A waveform of the microphone level while you talk, and spoken words shown dimmed until the task picks them up.
- Resting the pointer on the bar shows an X that minimizes it; a running task keeps going. A minimized bar comes back by itself only for a confirmation, an error that ended the task, or the final reply.
- Confirmations appear as a card with Cancel and Continue. Typing in the field below the card declines it and sends your words as a new instruction.
- Resting the pointer on a drawing shows an X that removes it. The agent's own clicks never do.
- The done check: a `done` after a click, Return or app launch is accepted only when the screen shows a change within about 1.5 seconds (and the opened app is in front). Screens with too few accessible elements to compare are not checked. The model is told once; a second refusal ends the task with "I'm not certain the last step worked."
- Sheets, dialogs, popovers and menus are recognized as layers: their controls are listed first and tagged `(in sheet)` and the like, and the screen shows the sheet's or dialog's text.
- Right before Return or Space, Freefall checks what the key would press in the live app and asks first if that is a Send or Delete-style button.
- Retries for transient provider failures (dropped connections, HTTP 500, 502, 503, 504 and 529, overload errors, cut-off streams, and 429 when the provider asks for a wait of 3 seconds or less): up to two within 6 seconds, only before any text has arrived.
- "page up", "page down", and "again" or "more" after an instant scroll, as instant commands.
- `--panel-snapshot` renders every command bar state in light and dark appearance. A new `FreefallUITests` test target covers the bar's logic.

- Learned per-app playbook: successful and failed steps are recorded in `Playbook.json` and shown to the model in later tasks in that app. Typed text and raw coordinate clicks are never stored. A task stopped at the step limit keeps its outcomes for "keep going".
- Per-app confirmation policy in Settings: **Never ask** skips Freefall's own prompts in trusted apps, and an `open` in a batch switches the policy to the opened app. Password prompts, guarded shortcuts and model-written confirms still ask.
- Voice: spoken abort/steer classification. A short phrase such as "stop" aborts; a request such as "stop the music" or "stop the music and open Mail" steers instead.
- Conversation mode: the microphone stays open after a task ends, and waits for a spoken reply to finish before listening.
- Local speech-to-text engine (WhisperKit) in Settings → Voice: on-device Core ML Whisper models, including a model already downloaded by the GhostPepper app referenced in place. Needs only the Microphone permission, with automatic fallback to Apple recognition when the local model is missing or fails to load.
- Model routing by evidence (opt-in, Settings → AI provider): routine tasks start on a fast model, a failed or step-limited task escalates the next one; decisions between tasks only, logged to the activity log.
- Optional action sounds (tick while acting, chime when done) and intent narration in model replies.
- Speculative screen observation while the user speaks, with a short backoff while secure keyboard entry is on, plus barge-in and echo guards for replies.
- Activity log in `~/Library/Application Support/Freefall/activity.log`, capped at 1 MB with one older file, and a Settings Health section with a safe smoke test.
- Point-click focus check: keys are refused when a bare point click focused a different text field.
- OpenCode 2.x support next to 1.x (HttpApi under `/api`, file-based agent config, no `--pure` flag). Helper sessions (smoke test, connection test, debug modes) no longer touch the app's shared `server.pid`, so they cannot stop a running OpenCode server.
- Build script guidance for stable signing with a development certificate.

### Changed

- Mouse movement must travel about 40 points to pause the agent; clicks, drags, scrolls and keys still pause at once.
- The risk gate also asks before OK or Yes in a warning dialog, Return or Space on a focused Send or Delete button, dragging onto the Trash, and typing destructive shell commands.
- Before a click, the target is checked again: a changed role, a label that became risky, or a covering window or dialog cancels the click.
- A failed command drops the rest of its batch, including lines still streaming, and the next screen lists what was skipped. A `done` in that turn is refused, and a task stops after three failing turns in a row that make no progress.
- Element ids that weren't on screen, `type` and `set` lines with an unclosed quote, and invalid lines after commands are refused before they run. Lines after `done` or `look` are ignored.
- A model-written `confirm` waives the risk gate's question only when it repeats the risky step's words, and covers a password-field prompt only when it mentions a password.
- In a sheet or dialog, the risk gate judges a button against that dialog's text instead of the whole screen.
- Clicks and `set` on a control that reads disabled are refused, after a short wait in case it is being enabled.
- Instant shortcuts depend on the app in front: "reload", "go back" and "go forward" run instantly only in browsers, tab shortcuts only in browsers, Finder and the terminals. In other apps those requests go to the model, so ⌘R is no longer pressed in Mail (Reply) or ⌘T in Mail (the Fonts panel).
- After a batch, the screen is looked at again while it still matches the old one (up to 1 s, 1.5 s after opening an app), so slow apps are not reported as unchanged. Fast apps cost nothing extra.
- Sparse screens are read in one pass together with their screenshot instead of two.
- A rejected `reasoning_effort` steps from none to minimal to low before the field is dropped, and the level is remembered across launches. Gemini 4 and Gemini 3 Flash models, which only work with thinking on, start at the lowest level they accept.
- Starting voice input also warms the provider connection.
- The model prompt: use only listed ids, a disabled control may be clicked right after the command that enables it, commands stay in English while typed text follows your language, and `wait` after `open` is rarely needed.
- Steers show in the command bar's conversation. Try Again repeats the original instruction without them.
- A confirmation is approved only by a click, or by Return on an empty field after the bar was focused and the card has been up for 0.4 seconds. The shortcut focuses the bar instead of hiding it while a confirmation waits.
- The finished state stays for a reading time based on the reply (8 to 30 seconds) and pauses while the bar is hovered or focused.

### Fixed

- The smoke test and Settings connection test no longer stop the app's running OpenCode server.
- A trusted app's confirmation policy no longer carries over to another app opened in the same batch.
- Conversation mode no longer cuts off the final spoken reply.
- The command bar cut its conversation, error messages included, down to a one-pixel sliver. Errors now show in full, with Try Again and Settings… buttons.
- Invisible characters (zero-width spaces, direction marks) in on-screen labels could hide a Send or Delete button from the risk gate. They are now removed.
- An approved `confirm` with unrelated text could cover a risky click that followed it (for example a `confirm "Open settings?"` before a click on "Delete account").
- After `open` gave up waiting for a slow app, the next `type` or `key` could land in the previous app. Keys now wait up to 500 ms for the opened app and are refused if another app is still in front. They are also refused while an unseen Gatekeeper or notification alert is in front.
- `set` could press ⌘A and type into a whole document or page when its click missed the field. It now refuses targets that can't take text and checks the focus before selecting.
- Opening a URL in the current tab could type it into a web page's field. It is now typed only when the address bar has the focus, and opens a new tab otherwise.
- The default Gemini preset paid for a rejected request on its first turn.

## 0.1.0 - 2026-12-15

First public release.

### Added

- Menu-bar app with a command bar (⌃⌥Space by default) for typed and spoken instructions.
- Real-time agent loop: observe the frontmost app, send it to the model, and run each command the moment its line arrives while the reply is still streaming.
- Line-based action language: `click`, `move`, `drag`, `scroll`, `type`, `set`, `key`, `open`, `wait`, `look`, `say`, `confirm`, `done`, and on-screen drawings (`circle`, `arrow`, `box`, `highlight`, `note`, `draw`, `clear`).
- Steering mid-task, double-Escape stop, and automatic pause when you use the mouse or keyboard.
- "Show me" answers with drawings on screen instead of clicks.
- Perception from the accessibility tree, with screenshots from a warm ScreenCaptureKit stream when the element list isn't enough.
- Voice input that sends at each short pause, and optional spoken replies.
- Model backends:
  - Claude Code CLI, using your Claude subscription, with a warm process and a standby.
  - Anthropic Messages API format: MiniMax, DeepSeek, Kimi (Moonshot), OpenRouter, Anthropic API and any other Anthropic-compatible endpoint.
  - OpenAI Chat Completions format: OpenAI, Google Gemini, Groq, LM Studio and any other OpenAI-compatible endpoint.
  - Ollama's native API for local models.
- Settings for the AI provider: API key, model, base URL, Refresh models and Test connection.
- Model menu in the command bar listing Claude Code models and configured API models.
- API keys stored in the macOS Keychain, never logged.
- Thinking turned off where providers allow it, with an automatic fallback for models that reject the setting.
- Safety layers: model-written `confirm`, a model-independent risk gate for send, buy and delete actions, approval for password fields and guarded shortcuts, password fields never read, and on-screen text treated as data.
- Debug modes: `--bench`, `--dry-run`, `--run-task` (one real task with confirmations declined and a 120 s timeout), `--list-models`, `--dump-screen`, `--panel-snapshot` and `--version`, with `--model <id>` and `--base-url <url>` options and `FREEFALL_<PRESET>_API_KEY` key overrides.
- Unit tests for the core logic, with a stub HTTP server and a fake Claude Code CLI, so tests need no network or keys.
- Build and signing scripts, CI, and project documentation.
