# Skydive Mac

> **Status: early, use with care.** Unit tests pass, but real clicks, typing, scrolling, dragging, MCP control and voice have not been tested in the live GUI yet.

A native Swift rewrite of [Open Skydive](https://github.com/Valen-Team/open-skydive) by Valen Team. Not affiliated with Valen Team. Apache-2.0, see `NOTICE`.

Control the frontmost Mac window with text or on-device dictation. Try `scroll down`, `click "Save"` or `圈出 500,500 标题`. Coordinates run from 0 to 1000 from the top left of the main display or selected region. Drag the floating panel away from the target. ⌥⌘S shows the panel and ⌥⌘X stops a task.

Review each input and press **Allow** once. Escape, outside input or a focus change cancels approval. Guide permits annotations only. Pause and resume require a fresh review. Interrupting active input ends the task. Revise replaces the goal and keeps up to six recent actions. Planning stops after 24 steps.

## Privacy and permissions

- Practice and local commands need no model. Desktop onboarding needs only Screen Recording, Accessibility and Input Monitoring. The panel lists missing permissions and opens Settings → Permissions. The input monitor retries when permission is granted. Ambiguous windows, inaccessible controls and secure input can prevent control.
- Microphone and Speech are optional for text and MCP. The first mic press requests them. In Voice (optional), select English or Chinese and press Install to let macOS download speech assets. Press the mic to start and again to submit. Audio stays on device.
- Model planning sends the goal, preferences, recent actions, OCR and accessibility labels and a JPEG to your saved endpoint. Text only omits images. Dual check also sends the goal, proposed input and observation to your decision endpoint, including for local inputs. Its target and goal probabilities must exceed 0.5 and risk must be below 0.5. It cannot grant Allow.
- Use an HTTPS base URL, or HTTP on loopback. Presets are editable. Settings persist in app defaults. Each connection has one non-syncing Keychain item sealed to this Mac using the Secure Enclave. Images and activity stay in memory. No telemetry, updater or built-in service.

## Build

Apple silicon, macOS 26+, Xcode 27.3, Swift 6.4 and XcodeGen. No package dependencies.

```sh
swift test
xcodegen generate
xcodebuild -project SkydiveMac.xcodeproj -scheme SkydiveMac -configuration Debug -derivedDataPath .build/xcode build
```

Output is `.build/xcode/Build/Products/Debug/Skydive Mac.app`. Ad hoc builds may lose permissions after each rebuild. On a team machine with a stable signing identity, append `CODE_SIGN_IDENTITY="Apple Development: Name (TEAMID)"` using the team's actual identity. Hardened runtime is enabled. Desktop control and the local socket require an unsandboxed app.

## MCP

Off by default. Enable MCP in Connections, save and keep the app running. Configure a stdio client with the absolute path to `Skydive Mac.app/Contents/MacOS/skydive-mcp` as its command. The socket at `~/Library/Application Support/SkydiveMac/mcp.sock` uses mode 0600. **Outside Practice, any process running as you can observe the screen while MCP is enabled.** The UID check cannot identify the program. The panel counts clients and observations.

Practice blocks `observe`, `locate` and `decide` because they capture the real desktop.

Tools are `observe` (JPEG and labels), `locate` (target), `decide` (goal and action, requires Dual), `annotate` (action), `act` (command or action) and `stop`. Try `{"command":"select all"}` for a dry run. Adding `"live":true` requests review. An action looks like `{"name":"mark","x":500,"y":500}`.

## QA on a separate Mac

1. Without permissions try Practice with `forest`, `title to Summit`, `favorite` and `mark 500,500`. Check each approval and clear the marks.
2. In a disposable editor test focus, region capture, dictation, both languages, pause, revision, denial and takeover during a drag. Move the pointer during review, change windows, then test secure input and revoked permissions.
3. With test endpoints verify the destination, image omission and a decision veto. Check MCP dry run, observation count, live approval and disconnect when disabled.
