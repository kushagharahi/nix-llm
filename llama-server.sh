#!/usr/bin/env bash

# Shared llama-server startup, health-check, remote access, and shutdown logic.
# Sourced by run-agentic.sh and run-llama-ui.sh.
#
# Functions:
#   start_llama_server PORT [HOST] [EXTRA_ARGS...]
#       Starts llama-server on PORT and HOST (default 127.0.0.1).
#       Waits for /health. Sets global LLAMA_PID and LLAMA_BASE_URL.
#       Returns 1 if the server fails to start.
#
#   stop_llama_server
#       Kills LLAMA_PID if set. Safe to call multiple times.
#
#   check_llama_server PORT
#       Returns 0 if a server is already healthy on PORT, 1 otherwise.
#
#   setup_remote_access PORT SCRIPT_DIR
#       Prompts for firewall access, opens iptables, generates API key.
#       Sets globals: OPEN_FIREWALL, REMOTE_ADDR, REMOTE_EXTRA_ARGS
#
#   teardown_remote_access_port PORT
#       Closes the iptables rule. Safe to call even if firewall wasn't opened.
#
# Globals expected (set by caller or env-setup.sh):
#   LLAMA_COMMON_ARGS  — common llama-server flags (from env-setup.sh)

LLAMA_PID=""
LLAMA_BASE_URL=""
OPEN_FIREWALL=false
REMOTE_EXTRA_ARGS=()
REMOTE_ADDR="127.0.0.1"

# Check if a llama-server is already running and healthy on the given port.
# Usage: check_llama_server [PORT]
check_llama_server() {
    local port="${1:-8080}"
    curl -s "http://${REMOTE_ADDR}:${port}/health" 2>/dev/null | grep -q '"ok"'
}

# Start llama-server and wait for it to be healthy.
# Usage: start_llama_server PORT [HOST] [EXTRA_ARGS...]
start_llama_server() {
    local port="$1"
    REMOTE_ADDR="${2:-127.0.0.1}"
    shift 2 2>/dev/null || shift $#
    local extra_args=("$@")

    echo "🚀 Starting llama API Server on http://${REMOTE_ADDR}:${port}"

    if command -v systemd-run >/dev/null 2>&1; then
        # Protect llama-server's mapped MoE weights in RAM so desktop apps are reclaimed first
        systemd-run --user --scope -p MemoryLow=26G -- \
            llama-server "${LLAMA_COMMON_ARGS[@]}" --host "$REMOTE_ADDR" --port "$port" "${extra_args[@]}" &> llama.log &
    else
        llama-server "${LLAMA_COMMON_ARGS[@]}" --host "$REMOTE_ADDR" --port "$port" "${extra_args[@]}" &> llama.log &
    fi
    LLAMA_PID=$!

    echo "⏳ Waiting for llama server (see llama.log)"

    local retries=0
    local max_retries=120
    while ! curl -s "http://${REMOTE_ADDR}:${port}/health" 2>/dev/null | grep -q '"ok"'; do
        if ! kill -0 "$LLAMA_PID" 2>/dev/null; then
            echo ""
            echo "❌ llama-server exited unexpectedly. Last 30 lines of llama.log:"
            tail -30 llama.log >&2
            LLAMA_PID=""
            return 1
        fi
        retries=$((retries + 1))
        if [ "$retries" -ge "$max_retries" ]; then
            echo "❌ Timed out waiting for llama-server to become healthy."
            tail -30 llama.log >&2
            kill "$LLAMA_PID" 2>/dev/null
            LLAMA_PID=""
            return 1
        fi
        sleep 3
    done

    LLAMA_BASE_URL="http://${REMOTE_ADDR}:${port}"
    echo "🟢 llama server ready at ${LLAMA_BASE_URL}"
    return 0
}

# Prompt for remote access and configure firewall + API key if accepted.
# Sets globals: OPEN_FIREWALL, REMOTE_ADDR, REMOTE_EXTRA_ARGS
# Usage: setup_remote_access PORT SCRIPT_DIR
setup_remote_access() {
    local port="$1"
    local script_dir="$2"

    read -p "⚠️  Open port ${port} in the firewall for remote access? (y/N, requires sudo): " confirm_firewall
    if [[ $confirm_firewall =~ ^[Yy]$ ]]; then
        OPEN_FIREWALL=true
    else
        OPEN_FIREWALL=false
    fi

    if [[ "$OPEN_FIREWALL" = true ]]; then
        if ! sudo iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
            echo "🔓 Opening port ${port} in iptables..."
            sudo iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
            echo "🔓 Port ${port} open."
        else
            echo "Port ${port} is already open in iptables. (it probably shouldn't be). It will get closed on exit."
        fi

        REMOTE_ADDR=$(hostname -I | awk '{print $1}')

        # Generate or reuse API key for remote access
        local key_file="${script_dir}/.llama-server-key"
        if [[ -z "${LLAMA_API_KEY:-}" && ! -s "$key_file" ]]; then
            od -An -N12 -tx1 /dev/urandom | tr -d ' \n' > "$key_file"
            chmod 600 "$key_file"
        fi
        local api_key="${LLAMA_API_KEY:-$(cat "$key_file")}"
        REMOTE_EXTRA_ARGS+=(--api-key "$api_key")
        echo "🔑 Remote access API Key: $api_key"
    else
        echo "⏭️  Skipping firewall. Server will only be accessible locally."
        REMOTE_ADDR="127.0.0.1"
        REMOTE_EXTRA_ARGS=()
    fi
}

# Close the firewall rule for a specific port.
# Usage: teardown_remote_access_port PORT
teardown_remote_access_port() {
    local port="$1"
    if [[ "$OPEN_FIREWALL" = true ]]; then
        echo "🔒 Closing port ${port}..."
        sudo iptables -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null
    fi
}

# Stop the llama-server process. Safe to call even if no server is running.
stop_llama_server() {
    if [ -n "$LLAMA_PID" ]; then
        kill "$LLAMA_PID" 2>/dev/null
        wait "$LLAMA_PID" 2>/dev/null || true
        LLAMA_PID=""
    fi
}