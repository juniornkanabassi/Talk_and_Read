#!/bin/zsh
# Runs the shared JuniorOS agent conformance harness on this checkout's real `talkread` CLI and MCP adapter, against
# the fake control socket in agent-conformance.fixture.json. No app, window, audio, microphone, network or real HOME:
# TALKREAD_HOME points at the harness's disposable home, so the CLI never starts Talk & Read.
# Usage: zsh Tools/agent-conformance.sh [report.json]   (default /private/tmp/talkread-conformance-report.json)
#        zsh Tools/agent-conformance.sh --capture-baseline   (only with main's CLI and adapter)
# TALKREAD_SCRATCH: the SwiftPM scratch path holding the built CLI and test bundle (default /private/tmp/talkread-build,
#   from `swift build --product TalkReadCLI` and `swift build --product TalkReadPackageTests` with that --scratch-path).
# TALKREAD_CLI: the built CLI (default $TALKREAD_SCRATCH/debug/TalkReadCLI). The app suite (T3) is test-mcp.mjs and the
#   prebuilt Swift tests (`swift test --skip-build`); the app target itself is not needed.
# TALKREAD_MCP: the adapter (default this checkout's mcp/talkread-mcp.mjs).
# AGENT_DEVELOPMENT_ROOT or DEVELOPMENT_ROOT: folder holding Tools/agent_conformance.py (default JuniorOS Development).
# Exit 0 only when every required rule passes. The scratch folder is removed on exit; the report stays.
set -euo pipefail
src="${0:A:h:h}"
development="${AGENT_DEVELOPMENT_ROOT:-${DEVELOPMENT_ROOT:-$HOME/JuniorOS/02 Projects/Development}}"
export TALKREAD_SCRATCH="${TALKREAD_SCRATCH:-/private/tmp/talkread-build}"
export TALKREAD_CLI="${TALKREAD_CLI:-$TALKREAD_SCRATCH/debug/TalkReadCLI}"
mcp="${TALKREAD_MCP:-$src/mcp/talkread-mcp.mjs}"
[[ -x $TALKREAD_CLI ]] || { print -u2 "No CLI at $TALKREAD_CLI: build it first or set TALKREAD_CLI."; exit 2 }
scratch=$(mktemp -d /private/tmp/talkread-conformance.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
node=$(command -v node)
argv() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" }
args=(--cli "$(argv "$TALKREAD_CLI")" --mcp "$(argv "$node" "$mcp")"
  --fixture "$src/Tools/agent-conformance.fixture.json" --baseline "$src/Tools/agent-conformance.baseline.json"
  --home "$scratch" --revision "${TALKREAD_REVISION:-$(git -C "$src" rev-parse HEAD)$(git -C "$src" diff --quiet HEAD -- || print -- -dirty)}")
if [[ "${1:-}" == --capture-baseline ]]; then
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --capture-baseline
else
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --run-app-suite --report "${1:-/private/tmp/talkread-conformance-report.json}"
fi
