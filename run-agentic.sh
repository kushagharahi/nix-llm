#!/usr/bin/env bash

export PI_VERSION="1.7.0"
export NPM_CONFIG_PREFIX="$(pwd)/.nix-node/pi-v${PI_VERSION}"
export PATH="$NPM_CONFIG_PREFIX/bin:$PATH"
# Install pi if not already present at this versioned prefix.
if [ ! -f "$NPM_CONFIG_PREFIX/bin/pi" ]; then
    echo "📦 Installing @earendil-works/pi-coding-agent @${PI_VERSION} locally to .nix-node..."
    # We use -g but because of the PREFIX above, it stays in this folder
    npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
fi

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-setup.sh"
source "$SCRIPT_DIR/llama-server.sh"

# Parse args — handle --remote flag
REMOTE=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --remote) REMOTE=true ;;
        *)        ARGS+=("$arg") ;;
    esac
done

parse_args "${ARGS[@]}" || exit 1

PORT=8080

# Graceful shutdown
cleanup() {
    # Kill the trap to prevent double-execution
    trap - EXIT INT TERM

    echo -e "\n\n🛑 Pi closed. Cleaning up..."
    teardown_remote_access_port "$PORT"
    stop_llama_server
    exit 0
}
# Trap exit signals (Ctrl+C, script end, etc.)
trap cleanup EXIT INT TERM

# Setup remote access if --remote flag was passed
if [[ "$REMOTE" == true ]]; then
    setup_remote_access "$PORT" "$SCRIPT_DIR"
fi

start_llama_server "$PORT" "${REMOTE_ADDR:-127.0.0.1}" --no-webui "${REMOTE_EXTRA_ARGS[@]}" || exit 1

# Tell the agent to use this repo's local config and session storage
export PI_CODING_AGENT_DIR="$SCRIPT_DIR/coding-agent"
export PI_TELEMETRY=0
export PI_SKIP_VERSION_CHECK=1

if [ ! -f "$PI_CODING_AGENT_DIR/auth.json" ] || ! grep -q '"llama.cpp"' "$PI_CODING_AGENT_DIR/auth.json"; then
    cat > "$PI_CODING_AGENT_DIR/auth.json" <<EOF
{
  "llama.cpp": {
    "type": "api_key",
    "key": "local",
    "env": {
      "LLAMA_BASE_URL": "$LLAMA_BASE_URL"
    }
  }
}
EOF
    chmod 600 "$PI_CODING_AGENT_DIR/auth.json"
fi

pi

cleanup