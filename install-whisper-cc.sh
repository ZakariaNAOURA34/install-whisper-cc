#!/usr/bin/env bash
# ============================================================================
# install-whisper-cc.sh
# Full automated setup for:
#   - Turbo Whisper (global voice dictation)
#   - faster-whisper-server (local transcription via Docker)
#   - Claude Code integration (Stop hook)
#   - systemd user service (restart always, starts at boot)
#
# Portable: works on any Ubuntu/Debian machine with
# Docker, Python 3.10+ and Git pre-installed.
#
# Idempotent: safe to re-run without breaking anything.
#
# Usage: chmod +x install-whisper-cc.sh && ./install-whisper-cc.sh
# ============================================================================

set -euo pipefail

# -- Configuration -----------------------------------------------------------
WHISPER_MODEL="Systran/faster-whisper-small"   # tiny, base, small, medium, large-v3
WHISPER_LANG="en"
HOTKEY='["ctrl", "shift", "space"]'
CONTAINER_NAME="faster-whisper-server"
INSTALL_DIR="$HOME/turbo-whisper"

# -- Colors ------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
info() { echo -e "${CYAN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1"; exit 1; }
step() { echo ""; echo -e "${BOLD}=== STEP $1 ===${NC}"; }

# ============================================================================
# PREREQUISITES
# ============================================================================
echo ""
echo "============================================"
echo "  Turbo Whisper + Claude Code — Installer"
echo "============================================"
echo ""

# OS
[[ "$(uname -s)" == "Linux" ]] || fail "This script is for Linux only."
info "OS: $(lsb_release -ds 2>/dev/null || cat /etc/os-release 2>/dev/null | grep PRETTY_NAME | cut -d= -f2 | tr -d '"')"

# Python >= 3.10
if command -v python3 &>/dev/null; then
    PY_MAJOR=$(python3 -c 'import sys; print(sys.version_info.major)')
    PY_MINOR=$(python3 -c 'import sys; print(sys.version_info.minor)')
    if (( PY_MAJOR < 3 || (PY_MAJOR == 3 && PY_MINOR < 10) )); then
        fail "Python 3.10+ required (found: ${PY_MAJOR}.${PY_MINOR})"
    fi
    ok "Python ${PY_MAJOR}.${PY_MINOR}"
else
    fail "python3 not found. Install python3 >= 3.10."
fi

# Docker
command -v docker &>/dev/null || fail "Docker not found. Install Docker first."
ok "Docker $(docker --version | grep -oP '\d+\.\d+\.\d+' | head -1)"

# Git
command -v git &>/dev/null || fail "Git not found. Install git first."
ok "Git $(git --version | grep -oP '\d+\.\d+\.\d+')"

# Microphone
if arecord -l &>/dev/null && [[ $(arecord -l 2>&1 | grep -cE "^card|^carte") -gt 0 ]]; then
    ok "Microphone(s) detected"
else
    warn "No microphone detected — Turbo Whisper needs one."
fi

# NVIDIA GPU detection
HAS_GPU=false
if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    HAS_GPU=true
    ok "NVIDIA GPU detected: $GPU_NAME"
else
    info "No NVIDIA GPU — CPU mode will be used"
fi

# Display server detection (for systemd service)
DISPLAY_VAR="${DISPLAY:-:0}"
SESSION_TYPE="${XDG_SESSION_TYPE:-x11}"
info "Display: $SESSION_TYPE ($DISPLAY_VAR)"

# ============================================================================
# STEP 1: System dependencies (sudo)
# ============================================================================
step "1/6: System dependencies"

DEPS_TO_INSTALL=()
ALL_DEPS=(portaudio19-dev python3-pyaudio xdotool xclip python3-venv libxcb-cursor0)

for pkg in "${ALL_DEPS[@]}"; do
    if dpkg -s "$pkg" &>/dev/null; then
        ok "$pkg already installed"
    else
        DEPS_TO_INSTALL+=("$pkg")
    fi
done

if [[ ${#DEPS_TO_INSTALL[@]} -gt 0 ]]; then
    info "Installing: ${DEPS_TO_INSTALL[*]}"
    sudo apt-get update -qq
    sudo apt-get install -y -qq "${DEPS_TO_INSTALL[@]}"
    ok "System dependencies installed"
else
    ok "All dependencies already present"
fi

# 'input' group for /dev/uinput access (evdev auto-type)
NEEDS_RELOGIN=false
if id -nG "$USER" | grep -qw input; then
    ok "User already in 'input' group"
else
    info "Adding $USER to 'input' group (required for auto-type)..."
    sudo usermod -aG input "$USER"
    ok "'input' group added — logout/login required"
    NEEDS_RELOGIN=true
fi

# ============================================================================
# STEP 2: Clone and install Turbo Whisper
# ============================================================================
step "2/6: Turbo Whisper"

if [[ -d "$INSTALL_DIR/.git" ]]; then
    info "Existing directory, updating..."
    cd "$INSTALL_DIR"
    git pull --ff-only 2>/dev/null || warn "git pull failed, keeping existing version"
else
    if [[ -d "$INSTALL_DIR" ]]; then
        warn "$INSTALL_DIR exists but is not a git repo, removing..."
        rm -rf "$INSTALL_DIR"
    fi
    info "Cloning repository..."
    git clone https://github.com/knowall-ai/turbo-whisper.git "$INSTALL_DIR"
    cd "$INSTALL_DIR"
fi

info "Virtual environment + Python install..."
python3 -m venv .venv
source .venv/bin/activate
pip install --upgrade pip -q
pip install -e . -q
TURBO_BIN="$(which turbo-whisper 2>/dev/null || echo "$INSTALL_DIR/.venv/bin/turbo-whisper")"
deactivate 2>/dev/null || true

ok "Turbo Whisper installed in $INSTALL_DIR"

# Wrapper in ~/.local/bin
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/turbo-whisper" << WRAPPER_EOF
#!/usr/bin/env bash
source "$INSTALL_DIR/.venv/bin/activate"
exec turbo-whisper "\$@"
WRAPPER_EOF
chmod +x "$HOME/.local/bin/turbo-whisper"

# Ensure ~/.local/bin is in PATH
if [[ ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
    SHELL_RC="$HOME/.bashrc"
    [[ -n "${ZSH_VERSION:-}" ]] && SHELL_RC="$HOME/.zshrc"
    if ! grep -q 'export PATH="$HOME/.local/bin:$PATH"' "$SHELL_RC" 2>/dev/null; then
        echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$SHELL_RC"
        info "~/.local/bin added to PATH in $SHELL_RC"
    fi
    export PATH="$HOME/.local/bin:$PATH"
fi

ok "Wrapper: ~/.local/bin/turbo-whisper"

# ============================================================================
# STEP 3: faster-whisper-server (Docker)
# ============================================================================
step "3/6: faster-whisper-server (Docker)"

# Find a free port (try 8000, then 8001..8010)
find_free_port() {
    for port in 8000 8001 8002 8003 8004 8005 8006 8007 8008 8009 8010; do
        if ! ss -tlnH "sport = :$port" 2>/dev/null | grep -q LISTEN && \
           ! docker ps --format '{{.Ports}}' 2>/dev/null | grep -q "0.0.0.0:${port}->"; then
            echo "$port"
            return
        fi
    done
    fail "No free port found between 8000 and 8010"
}

# If container already exists and is running, get its port
WHISPER_PORT=""
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"; then
    WHISPER_PORT=$(docker port "$CONTAINER_NAME" 8000 2>/dev/null | head -1 | cut -d: -f2)
    info "Existing container already running on port $WHISPER_PORT"

    CURRENT_RESTART=$(docker inspect --format='{{.HostConfig.RestartPolicy.Name}}' "$CONTAINER_NAME" 2>/dev/null)
    if [[ "$CURRENT_RESTART" != "always" ]]; then
        info "Updating restart policy to 'always'..."
        docker update --restart always "$CONTAINER_NAME" >/dev/null
        ok "Restart policy updated"
    else
        ok "Restart policy already 'always'"
    fi
else
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"; then
        info "Stopped container found, removing..."
        docker rm "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi

    WHISPER_PORT=$(find_free_port)
    info "Free port found: $WHISPER_PORT"

    if [[ "$HAS_GPU" == true ]]; then
        DOCKER_IMAGE="fedirz/faster-whisper-server:latest-cuda"
        GPU_FLAG="--gpus=all"
        info "GPU mode enabled"
    else
        DOCKER_IMAGE="fedirz/faster-whisper-server:latest-cpu"
        GPU_FLAG=""
        info "CPU mode"
    fi

    info "Starting (model: ${WHISPER_MODEL##*/})..."
    info "First run: downloading image + model (~2 GB)..."

    # shellcheck disable=SC2086
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart always \
        $GPU_FLAG \
        -p "${WHISPER_PORT}:8000" \
        -v "$HOME/.cache/huggingface:/root/.cache/huggingface" \
        -e WHISPER__MODEL="$WHISPER_MODEL" \
        "$DOCKER_IMAGE"

    ok "Container started on port $WHISPER_PORT"
fi

info "Checking server (may take 30-60s on first run)..."
READY=false
for i in $(seq 1 60); do
    if curl -s -o /dev/null -w '' "http://localhost:${WHISPER_PORT}/health" 2>/dev/null; then
        READY=true
        break
    fi
    printf "."
    sleep 2
done
echo ""

if [[ "$READY" == true ]]; then
    ok "Whisper server ready (port $WHISPER_PORT)"
else
    warn "Server not ready yet — model is still downloading."
    warn "Monitor: docker logs -f $CONTAINER_NAME"
fi

# ============================================================================
# STEP 4: Turbo Whisper configuration
# ============================================================================
step "4/6: Turbo Whisper configuration"

CONFIG_DIR="$HOME/.config/turbo-whisper"
CONFIG_FILE="$CONFIG_DIR/config.json"
mkdir -p "$CONFIG_DIR"

cat > "$CONFIG_FILE" << CONFIG_EOF
{
  "api_url": "http://localhost:${WHISPER_PORT}/v1/audio/transcriptions",
  "api_key": "",
  "hotkey": ${HOTKEY},
  "language": "${WHISPER_LANG}",
  "auto_paste": true,
  "copy_to_clipboard": true,
  "typing_delay_ms": 5,
  "claude_integration": true,
  "claude_integration_port": 7878
}
CONFIG_EOF

chmod 600 "$CONFIG_FILE"
ok "Config: $CONFIG_FILE (port $WHISPER_PORT, lang $WHISPER_LANG)"

# ============================================================================
# STEP 5: Claude Code integration
# ============================================================================
step "5/6: Claude Code integration"

HOOKS_DIR="$HOME/.claude/hooks"
HOOK_FILE="$HOOKS_DIR/post-response.sh"
SETTINGS_FILE="$HOME/.claude/settings.json"

mkdir -p "$HOOKS_DIR"

cat > "$HOOK_FILE" << 'HOOK_EOF'
#!/bin/bash
INPUT=$(cat)
STOP_HOOK_ACTIVE=$(echo "$INPUT" | jq -r '.stop_hook_active')

if [ "$STOP_HOOK_ACTIVE" = "true" ]; then
  exit 0
fi

curl -s -X POST http://localhost:7878/ready > /dev/null 2>&1
exit 0
HOOK_EOF
chmod +x "$HOOK_FILE"
ok "Hook: $HOOK_FILE"

# Merge into settings.json (never overwrite existing settings)
python3 << 'PYEOF'
import json, os, sys

settings_path = os.path.expanduser("~/.claude/settings.json")
hook_cmd = os.path.expanduser("~/.claude/hooks/post-response.sh")
hook_cmd = os.path.abspath(hook_cmd)

if os.path.isfile(settings_path):
    with open(settings_path, "r") as f:
        settings = json.load(f)
else:
    settings = {}

if "hooks" not in settings:
    settings["hooks"] = {}

hook_entry = {
    "hooks": [
        {
            "type": "command",
            "command": hook_cmd,
            "timeout": 10
        }
    ]
}

# Format: hooks.Stop = [{ hooks: [{ type, command, timeout }] }]
# Note: Stop does not support matcher
if "Stop" not in settings["hooks"]:
    settings["hooks"]["Stop"] = [hook_entry]
else:
    existing_cmds = []
    for entry in settings["hooks"]["Stop"]:
        if isinstance(entry, dict) and "hooks" in entry:
            for h in entry["hooks"]:
                if isinstance(h, dict):
                    existing_cmds.append(h.get("command", ""))
    if hook_cmd in existing_cmds:
        print("Hook already present in settings.json")
        sys.exit(0)
    settings["hooks"]["Stop"].append(hook_entry)

# Clean up old format (postResponse) if it exists
if "postResponse" in settings["hooks"]:
    del settings["hooks"]["postResponse"]
    print("Old postResponse format removed")

with open(settings_path, "w") as f:
    json.dump(settings, f, indent=2)
    f.write("\n")

print("settings.json updated")
PYEOF

ok "Claude Code configured"

# ============================================================================
# STEP 6: systemd service (restart always, starts at boot)
# ============================================================================
step "6/6: systemd service (restart always + starts at boot)"

SERVICE_DIR="$HOME/.config/systemd/user"
SERVICE_FILE="$SERVICE_DIR/turbo-whisper.service"
mkdir -p "$SERVICE_DIR"

cat > "$SERVICE_FILE" << SERVICE_EOF
[Unit]
Description=Turbo Whisper — Voice dictation
After=graphical-session.target
Wants=graphical-session.target

[Service]
Type=simple
ExecStart=${INSTALL_DIR}/.venv/bin/turbo-whisper
Restart=always
RestartSec=3
Environment=DISPLAY=${DISPLAY_VAR}
Environment=XDG_SESSION_TYPE=${SESSION_TYPE}
Environment=PATH=${INSTALL_DIR}/.venv/bin:/usr/local/bin:/usr/bin:/bin
Environment=HOME=${HOME}

[Install]
WantedBy=default.target
SERVICE_EOF

ok "Service: $SERVICE_FILE"

systemctl --user daemon-reload
systemctl --user enable turbo-whisper.service 2>/dev/null
ok "Service enabled at boot"

systemctl --user stop turbo-whisper.service 2>/dev/null || true
pkill -f "turbo-whisper" 2>/dev/null || true
sleep 1

systemctl --user start turbo-whisper.service
ok "Service started"

if command -v loginctl &>/dev/null; then
    if ! loginctl show-user "$USER" --property=Linger 2>/dev/null | grep -q "yes"; then
        info "Enabling linger (requires sudo)..."
        sudo loginctl enable-linger "$USER" 2>/dev/null && ok "Linger enabled" \
            || warn "Cannot enable linger. Service will only start after login."
    else
        ok "Linger already enabled"
    fi
fi

OLD_DESKTOP="$HOME/.config/autostart/turbo-whisper.desktop"
if [[ -f "$OLD_DESKTOP" ]]; then
    rm -f "$OLD_DESKTOP"
    info "Old autostart file removed (replaced by systemd)"
fi

# ============================================================================
# SUMMARY
# ============================================================================
echo ""
echo "============================================"
echo -e "${GREEN}  Installation complete!${NC}"
echo "============================================"
echo ""
echo "  Components:"
echo "  ─────────────────────────────────────────"
echo "  Turbo Whisper     : $INSTALL_DIR"
echo "  Wrapper           : ~/.local/bin/turbo-whisper"
echo "  Config            : $CONFIG_FILE"
echo "  Whisper server    : Docker '$CONTAINER_NAME' (port $WHISPER_PORT, restart always)"
echo "  Model             : ${WHISPER_MODEL##*/}"
echo "  Claude Code hook  : $HOOK_FILE"
echo "  systemd service   : turbo-whisper.service (restart always)"
echo ""
echo "  Useful commands:"
echo "  ─────────────────────────────────────────"
echo "  Service status    : systemctl --user status turbo-whisper"
echo "  Service logs      : journalctl --user -u turbo-whisper -f"
echo "  Restart service   : systemctl --user restart turbo-whisper"
echo "  Docker logs       : docker logs -f $CONTAINER_NAME"
echo "  Test Whisper      : curl http://localhost:$WHISPER_PORT/health"
echo "  Edit config       : nano $CONFIG_FILE"
echo ""
echo "  Hotkey: Ctrl+Shift+Space to dictate"
echo ""

if [[ "$NEEDS_RELOGIN" == true ]]; then
    echo -e "${YELLOW}  ACTION REQUIRED:${NC}"
    echo -e "${YELLOW}  Log out and log back in (or reboot)${NC}"
    echo -e "${YELLOW}  to activate the 'input' group (keyboard auto-type).${NC}"
    echo ""
fi
