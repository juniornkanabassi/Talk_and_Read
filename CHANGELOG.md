# Changelog

Talk & Read's release history from 1.4.0 on. Earlier versions are recorded by their `vX.Y.Z` tags and the project memory. Maturity is α until Junior calls the app finished.

## [Unreleased]

## [1.4.0] - 2026-11-27

α. Additive only: every existing command, flag, exit code, JSON field and MCP reply is unchanged.

### Added

- MCP: the 2026-07-28 revision beside `initialize`, served per request. `server/discover` lists the revision, the tools capability and short instructions. `tools/list` adds a title, the four behaviour hints (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) and an `outputSchema` to each of the 40 tools. `tools/call` adds `structuredContent` (the CLI's JSON reply) beside the same text. Modern results carry `resultType` and `serverInfo` with the app version, and discovery and tool lists are marked `ttlMs: 0`, `cacheScope: private`. Callers who keep using `initialize` see no change.
- MCP: on the 2026-07-28 path, an unknown argument, a wrong type, a value outside the allowed list or a missing required argument returns `isError: true` naming the problem, and nothing reaches the app. The legacy path keeps its -32602 for unknown arguments.
- CLI: `talkread --version` prints `talkread 1.4.0`, offline.
- CLI: `talkread manifest` prints `{name, version, tools}`: the `mcp-manifest` tools in the same order with each tool's title and hints. `mcp-manifest` itself is unchanged.
- `Tools/agent-conformance.sh` runs the shared JuniorOS conformance harness on the real CLI and adapter against a fake control socket, compared with a baseline captured from 9417451.

### Changed

- MCP: `initialize` offering 2025-11-25 is now answered with 2025-11-25 (it was 2025-06-18). Every other offer still gets 2025-06-18.
- MCP: when no app Info.plist sits beside the adapter, `serverInfo.version` comes from `talkread manifest` instead of the fixed 0.1.0.
