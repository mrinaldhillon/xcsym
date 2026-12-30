#!/usr/bin/env bash
# Build the xcsym Swift MCP server.
#
# Usage:
#   ./scripts/build.sh           # release build (default)
#   ./scripts/build.sh --debug   # debug build
#
# Prefer `make build` / `make build-debug` from the repo root.

set -euo pipefail

# Resolve the repo root (this script lives in scripts/).
PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE_DIR="${PLUGIN_DIR}/service"

MODE="release"
if [[ "${1:-}" == "--debug" ]]; then
    MODE="debug"
fi

if ! command -v swift &>/dev/null; then
    echo "ERROR: swift not found. Install Xcode command-line tools first." >&2
    exit 1
fi

echo "==> Building xcsym (${MODE})"
cd "$SERVICE_DIR"

if [[ "$MODE" == "release" ]]; then
    swift build -c release --only-use-versions-from-resolved-file
    BINARY=".build/release/xcsym"
else
    swift build --only-use-versions-from-resolved-file
    BINARY=".build/debug/xcsym"
fi

if [[ ! -f "$BINARY" ]]; then
    # SPM sometimes puts the binary in arch-specific dirs without the symlink
    BINARY=$(find .build -name xcsym -type f -perm -u+x | grep "/${MODE}/" | head -1)
fi

echo "==> Built: service/${BINARY}"
echo ""
echo "To install this plugin locally:"
echo "  /plugin marketplace add ${PLUGIN_DIR}"
echo "  /plugin install xcsym@xcsym"
