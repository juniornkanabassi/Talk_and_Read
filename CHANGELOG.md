# Changelog

Talk & Read's release history from 1.4.0 on. Earlier versions are recorded by their `vX.Y.Z` tags and the project memory. Maturity is α until Junior calls the app finished.

## [Unreleased]

## [1.6.0] - 2026-11-30

### Added

- First-run setup downloads the reading voice and dictation model automatically, with progress and retry controls.
- Guided microphone and Accessibility steps, with optional Screen Recording and a final shortcut guide.
- Skippable reading and dictation demos, with a selectable sample paragraph and a shortcut settings button.

### Changed

- New installations start with Heart (Kokoro). Existing voice choices are preserved.
- Includes the former Alpha's microphone and dictation improvements already merged into 1.5.0, and the microphone sample-rate fix from 1.5.2.

## [1.5.2] - 2026-11-28

α. Every CLI and MCP contract is unchanged apart from the version number.

### Fixed

- Dictation records at whatever sample rate the microphone runs at (44.1, 48, 96 kHz and the rest). After a mic moved port or changed rate, the input was opened at its old rate and refused ("format mismatch"), so dictation said "no audio" or "No microphone found" with the ZOOM UAC-232 at 44.1 kHz. The rate now comes from the device itself, and the "would not start" log line names both rates and the device.

## [1.5.1] - 2026-11-27

α. Fixes from the final release review. Every CLI and MCP contract is unchanged apart from the version number.

### Fixed

- Dictation: when the chosen microphone disappears during a recording and the system default takes over, the controller's microphone notice now changes to "Mic not found, using …", including for a mic that was selected and then would not start. The pill shows it until the first words appear, the same rule as the other microphone notices; once words show, the words stay.
- `release.sh --promote`: when the appcast changes, or cannot be written, after GitHub has already been marked a full release, the error now says GitHub is promoted and that rerunning `--promote` finishes the feed. Exit code unchanged (1).

## [1.5.0] - 2026-11-27

α. Merges the installed Alpha's dictation work (branch `airpods-mic`, 409f60f) and the release-channel icons (branch `channel-icons`) into the 1.4.0 agent interface. Every 1.4.0 CLI and MCP contract is kept.

### Added

- Dictation: an Automatic microphone choice (`talkread mic auto`, and in the menu and Settings): the system default, except this Mac's own microphone while Bluetooth headphones such as AirPods are the input.
- App icons by release channel: orange for alpha, light blue for beta, white for stable (`RELEASE_CHANNEL`, or the existing `TALKREAD_ALPHA`/`TALKREAD_BETA` build flags).
- `build.sh`: `TALKREAD_ALPHA=1` builds a side-by-side Talk & Read Alpha with its own bundle id and data folder, updates off.

### Changed

- Dictation works with AirPods: the start and stop sounds play off the main thread through players kept for the app's life, and the input reopens on a route change.
- Dictation starts faster: the microphone opens on its own (about 140 ms instead of 250 to 800), the next engine is made between dictations so Control+` starts as fast as the hold key, and the start sound plays as the input goes live, every time.
- Dictation no longer reports "no audio" when the microphone settles slowly: Bluetooth-aware wait for the first audio, a 0.3 s settle before a reopen, and one more attempt; when only the output moved, the running mic restarts in place.
- No copy of each recording is kept in memory; stopping a read also stops the system voice.
- CLI and MCP: the `mic` description now names `auto` (legacy `tools/list` and `mic --help` change by that one sentence).
- `build.sh` refuses an icon channel that conflicts with `TALKREAD_ALPHA` or `TALKREAD_BETA`; `release.sh --promote` refuses a beta that carries the blue (or orange) icon, before it changes the GitHub release or the appcast, since a full release needs a white-icon build; any other beta is promoted as before.

## [1.4.0] - 2026-11-27

α. Additive: every existing command, flag, exit code, JSON field and `initialize`-era MCP reply is unchanged. The one behaviour change is listed under Changed.

### Added

- MCP: the 2026-07-28 revision beside `initialize`, served per request. `server/discover` lists the revision, the tools capability and short instructions. `tools/list` adds a title, the four behaviour hints (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) and an `outputSchema` to each of the 40 tools, and the description says why a hint takes the safer value (a possible model download, what `force` does for that command (taking over or stopping another caller's read, or dropping, stopping or cancelling their dictation), a replaced reading position, update checks a setting turns on). The modern list carries these descriptions; the legacy list keeps the old ones. `tools/call` adds `structuredContent` (the CLI's JSON reply) beside the same text. Modern results carry `resultType` and `serverInfo` with the app version, and discovery and tool lists are marked `ttlMs: 0`, `cacheScope: private`. Callers who keep using `initialize` see no change.
- MCP: a request is on the 2026-07-28 path when it is `server/discover` or its `_meta` carries either namespaced key; both `protocolVersion` and `clientCapabilities` are then required (-32602 otherwise, -32022 for another revision). `arguments` may be left out (`{}`), but null, an array or a scalar is -32602. On that path, an unknown argument, a wrong type (an explicit null included), a value outside the allowed list or a missing required argument returns `isError: true` naming the problem, and nothing reaches the app. The legacy path keeps its -32602 for unknown arguments.
- CLI: `talkread --version` prints `talkread 1.4.0`, offline.
- CLI: `talkread manifest` prints `{name, version, tools}`: the `mcp-manifest` tools in the same order with each tool's title and hints. `mcp-manifest` itself is unchanged.
- `Tools/agent-conformance.sh` runs the shared JuniorOS conformance harness on the real CLI and adapter against a fake control socket, compared with a baseline captured from 9417451.

### Changed

- MCP: `initialize` offering 2025-11-25 is now answered with 2025-11-25 (it was 2025-06-18). Every other offer still gets 2025-06-18.
- MCP: a request whose `_meta` carries only `io.modelcontextprotocol/clientCapabilities` was served as a legacy request (and a tool call ran); it is now refused with -32602 until it also names the protocol version.
- MCP: when no app Info.plist sits beside the adapter, `serverInfo.version` comes from `talkread manifest` instead of the fixed 0.1.0.
