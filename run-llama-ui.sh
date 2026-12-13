#!/usr/bin/env bash

# Prevent uv from downloading its own unpatched pythons
export UV_PYTHON_PREFERENCE=managed
export UV_PYTHON=$(which python3)

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-setup.sh"
source "$SCRIPT_DIR/llama-server.sh"
source "$SCRIPT_DIR/mcp.sh"

parse_args "$@" || exit 1

PORT="8001"

# Graceful shutdown
cleanup() {
    # Kill the trap to prevent double-execution
    trap - EXIT INT TERM

    # Remove firewall rule if added
    teardown_remote_access_port "$PORT"

    # Kill all MCP servers via shared helper
    stop_all_mcp_servers

    # Kill the llama server specifically
    stop_llama_server

    exit 0
}
# Trap exit signals (Ctrl+C, script end, etc.)
trap cleanup EXIT INT TERM


# Setup remote access (firewall + API key) — the web UI is the thing you
# typically browse to from other machines, so always prompt here.
setup_remote_access "$PORT" "$SCRIPT_DIR"

# Start all MCP servers (installs deps, starts DDG + Playwright)
start_all_mcp_servers

start_llama_server "$PORT" "$REMOTE_ADDR" \
    --webui-mcp-proxy --ui-mcp-proxy-allow-private-urls \
    --webui-config-file ./uiConfig.json "${REMOTE_EXTRA_ARGS[@]}" || exit 1

wait $LLAMA_PID