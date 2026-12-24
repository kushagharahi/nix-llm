#!/usr/bin/env bash
# Start llama-server standalone, with optional remote access.
#
# Usage:
#   ./run-llama-server.sh              # local only
#   ./run-llama-server.sh --remote     # prompt for firewall + API key
#   ./run-llama-server.sh --remote --port 9090

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-setup.sh"
source "$SCRIPT_DIR/llama-server.sh"

# Parse args
REMOTE=false
PORT=8080
ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --remote) REMOTE=true; shift ;;
        --port)   PORT="${2:?--port requires a value}"; shift 2 ;;
        *)        ARGS+=("$1"); shift ;;
    esac
done

parse_args "${ARGS[@]}" || exit 1

# Graceful shutdown
cleanup() {
    trap - EXIT INT TERM

    echo -e "\n\n🛑 Server shutting down..."
    teardown_remote_access_port "$PORT"
    stop_llama_server

    exit 0
}
trap cleanup EXIT INT TERM

if [[ "$REMOTE" == true ]]; then
    setup_remote_access "$PORT" "$SCRIPT_DIR"
fi

start_llama_server "$PORT" "${REMOTE_ADDR:-127.0.0.1}" --no-ui "${REMOTE_EXTRA_ARGS[@]}" || exit 1

echo "📡 Server running. Press Ctrl+C to stop."
wait $LLAMA_PID