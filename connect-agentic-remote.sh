#!/usr/bin/env bash
# Connect pi to a remote llama-server (for Mac or any machine without a local GPU build).
#
# Usage:
#   LLAMA_BASE_URL=http://192.168.1.100:8001 ./run-agentic-remote.sh
#   ./run-agentic-remote.sh http://192.168.1.100:8001
#
# Or just set LLAMA_BASE_URL in your environment and run this script.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Accept URL as first argument or from environment
if [[ $# -ge 1 ]]; then
    export LLAMA_BASE_URL="$1"
elif [[ -z "${LLAMA_BASE_URL:-}" ]]; then
    echo "❌ No server URL provided."
    echo "Usage: $0 <http://host:port>"
    echo "   or: LLAMA_BASE_URL=http://host:port $0"
    exit 1
fi

echo "🔗 Connecting to llama-server at $LLAMA_BASE_URL"

# Verify the server is reachable
if ! curl -s "${LLAMA_BASE_URL}/health" | grep -q '"ok"'; then
    echo "❌ Cannot reach llama-server at $LLAMA_BASE_URL"
    echo "   Is the server running? Try: curl ${LLAMA_BASE_URL}/health"
    exit 1
fi

echo "🟢 Server is healthy!"

export PI_VERSION="1.7.0"
export NPM_CONFIG_PREFIX="$(pwd)/.nix-node/pi-v${PI_VERSION}"
export PATH="$NPM_CONFIG_PREFIX/bin:$PATH"

# Install pi if not already present
if [ ! -f "$NPM_CONFIG_PREFIX/bin/pi" ]; then
    echo "📦 Installing @earendil-works/pi-coding-agent @${PI_VERSION} locally to .nix-node..."
    npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
fi

export PI_CODING_AGENT_DIR="$SCRIPT_DIR/coding-agent"
export PI_TELEMETRY=0
export PI_SKIP_VERSION_CHECK=1

# Write auth.json pointing at the remote server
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

echo "🚀 Starting pi agent..."
pi