# Skydive Mac: design

Native Swift rewrite of Open Skydive (Apache-2.0, https://github.com/Valen-Team/open-skydive, source studied at
commit cc2df15). Mac only. The user controls the desktop by voice or text; a model proposes
actions; the user approves each one.

## Fixed decisions
1. Swift 6 strict concurrency, SwiftUI + AppKit, macOS 26+, Apple silicon. Apple frameworks only, no packages.
2. No built-in hosted service. The only hosts contacted are the one model endpoint and the one optional decision
   endpoint that the user saved. No Valen hosted URL, no TypeSafe/Jev, no internal proxy profiles, no telemetry, no updater.
3. Every input action (click, type, key, scroll) needs an explicit Allow. No countdown auto-run, no "fast clicks"
   bypass. Annotations (mark, arrow, draw, clear) need no approval.
4. A plan is one step at a time. After an allowed action, capture again and plan again, up to a fixed step limit.

## Modules
`SkydiveCore` (SwiftPM library, no UI, unit tested) and `SkydiveMac` (app target, XcodeGen) and `skydive-mcp`
(stdio command line tool in the app bundle).

Core:
- `Action`: enum with associated values; strict decoding and limits ported from `src/actions.mjs`. Coordinates 0...1000
  on the captured region. Unknown names or fields out of range are rejected.
- `LocalCommands`: port of `src/local.mjs` + `src/fast.mjs`, Chinese and English, works with no model.
- `Session`: actor with one explicit state enum (idle, listening, planning, awaitingApproval(Proposal), performing,
  stopped(reason), failed). All transitions go through one reducer. A new instruction, stop or takeover cancels the old plan.
  A `Proposal` has an ID; Allow for an old ID does nothing.
- `Planner` protocol. Adapters: OpenAI Responses, Anthropic Messages, OpenAI-compatible chat (OpenRouter, DeepSeek,
  Ollama, LM Studio, custom). Streaming where the source streams. Screen text is untrusted data in the prompts.
- `TextPlanner`: OCR/accessibility labels only, no image, for text-only models.
- `DecisionClient`: optional `/v1/decisions` second check (target, risk, goal) for "dual" mode. User URL only.
  Disagreement or failure blocks the click. It can never approve an action.
- `Connection`: validated value type (kind, base URL, model). HTTPS, or HTTP only for loopback. No user info, query or
  fragment. `Egress`: the only type that owns a URLSession (ephemeral, no cookies/cache). It is made from one Connection, sends only
  to that origin, refuses redirects, and holds that connection's key only.
- `RiskPolicy`: local, deterministic. Flags secure text fields, terminals, password managers, System Settings, and labels
  for send/delete/pay/credentials (zh + en). Flagged = red warning in the approval and no default button. Typing or
  keys in a secure field is refused.

App:
- Capture: ScreenCaptureKit, main display or chosen region, own windows excluded. Images stay in memory.
- OCR: Vision. Speech: SpeechAnalyzer/SpeechTranscriber on device only, zh-CN and en-US, with live partial text. No server fallback.
- Input: CGEvent + Accessibility. The proposal records pid, window ID, frame, focused element and an image
  patch around the target. Check all again just before the event is posted; a mismatch cancels and plans again.
- Takeover: listen-only CGEventTap for Escape, key and mouse activity (own events are tagged with eventSourceUserData and ignored).
  If the tap cannot start or is disabled, desktop control is off and the UI says why. Never silent.
- Desktop onboarding requires only Screen Recording, Accessibility and Input Monitoring. The panel lists missing
  permissions and opens Settings → Permissions. Show live status and deep links. Group Microphone and Speech under
  “Voice (optional)”. Request them on first mic press, never at launch. Text and MCP work without either grant.
- UI: compact floating panel (input, mic, status, approval card, stop), overlay window for annotations, region picker,
  practice canvas (poster: palette, title, favorite, marks) that needs no permission, activity list in memory, Settings.
  Chinese and English string catalog. The place that data goes to is shown at all times in the panel.
- Keys: Keychain, this device only, one item per connection. No .env and no process environment.
- MCP: `skydive-mcp` (stdio) talks to the app over a Unix socket in the app's Application Support folder, mode 0600, peer UID
  checked. Off by default, switch in Settings. Tools: observe, locate, decide, annotate, act, stop. `act` goes through the same approval.

## Not ported, with reason
Windows and X11 (Mac only); Electron packaging; benchmarks and demo recorders; Tesseract and sherpa-onnx (Apple
frameworks replace them); hosted Valen and Jev (requested removal); countdown and fast clicks (unsafe);
speculative planning on partial speech (sends screens before the user finishes speaking).

## Tests
Swift Testing for Core: action decoding, local commands (port the source cases), session transitions, stale
approvals, cancel races, each adapter's request and stream parsing with URLProtocol stubs, egress origin/redirect/HTTP rules, risk
policy, MCP protocol. A test scans the sources for hard-coded hosts outside the preset list. App target builds with no warnings.

## Approval and input rules (these override the text above)
- The panel is a non-activating NSPanel. It takes key focus only while the user types an instruction. Before posting it resigns
  key, then confirms that the target app, window and focused element are the recorded ones.
- While awaitingApproval, pointer movement and clicks inside the panel are not takeover. Escape, a target focus change, or a click or
  key outside the panel cancels the proposal. While performing, any real user input cancels.
- Allow consumes the proposal ID exactly once. Order: consume, recheck, then for each event test a synchronous cancel token and
  post. On cancel always release held buttons and modifiers.
- Approval is needed for move, click, double-click, right-click, drag, scroll, type and key.
- Secure event input hides keys, also Escape, from the tap. While `IsSecureEventInputEnabled()` is true, refuse all input.
- No App Sandbox (Accessibility control of other apps and the socket need this). Hardened runtime on. Sign with a stable identity
  when one exists; ad hoc builds can lose their permissions after each rebuild, and the README says so.
- Network exception to decision 2: macOS may download Apple's speech model, only after the user presses Install.
- MCP: the peer UID check does not identify the client program. The panel shows when a client is connected and each time it
  observes the screen. `act` defaults to dry run; `live: true` still needs Allow. `act` accepts local commands.
- Also port: pause and resume, global hotkeys (Carbon RegisterEventHotKey), annotation-only (guide) mode, custom instructions (1200
  characters), revision of a running task, short action memory for the planner.
- Plans are one step, so responses are not streamed. Remove streaming from the adapters and tests.
