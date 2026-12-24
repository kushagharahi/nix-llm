#!/usr/bin/env bash
# Connect pi to a remote llama-server (for Mac or any machine without a local GPU build).
#
# Usage:
#   LLAMA_BASE_URL=http://192.168.1.100:8001 ./connect-agentic-remote.sh
#   ./connect-agentic-remote.sh http://192.168.1.100:8001 [api-key]
#
# Or just set LLAMA_BASE_URL (and optionally LLAMA_API_KEY) in your environment.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Accept URL (and optional API key) from arguments or environment
if [[ $# -ge 1 ]]; then
    export LLAMA_BASE_URL="${1%/}"
    if [[ $# -ge 2 ]]; then
        export LLAMA_API_KEY="$2"
    fi
elif [[ -z "${LLAMA_BASE_URL:-}" ]]; then
    echo "❌ No server URL provided."
    echo "Usage: $0 <http://host:port> [api-key]"
    echo "   or: LLAMA_BASE_URL=http://host:port [LLAMA_API_KEY=...] $0"
    exit 1
else
    export LLAMA_BASE_URL="${LLAMA_BASE_URL%/}"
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
export NPM_CONFIG_PREFIX="$SCRIPT_DIR/.nix-node/pi-v${PI_VERSION}"
export PATH="$NPM_CONFIG_PREFIX/bin:$PATH"

# Install pi if not already present
if [ ! -f "$NPM_CONFIG_PREFIX/bin/pi" ]; then
    echo "📦 Installing @earendil-works/pi-coding-agent @${PI_VERSION} locally to .nix-node..."
    npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
fi

export PI_CODING_AGENT_DIR="$SCRIPT_DIR/coding-agent"
export PI_TELEMETRY=0
export PI_SKIP_VERSION_CHECK=1

# Write/update auth.json pointing at the remote server
API_KEY="${LLAMA_API_KEY:-local}"
cat > "$PI_CODING_AGENT_DIR/auth.json" <<EOF
{
  "llama.cpp": {
    "type": "api_key",
    "key": "$API_KEY",
    "env": {
      "LLAMA_BASE_URL": "$LLAMA_BASE_URL"
    }
  }
}
EOF
chmod 600 "$PI_CODING_AGENT_DIR/auth.json"

echo "🚀 Starting pi agent..."
pi