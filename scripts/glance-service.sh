#!/usr/bin/env bash
#
# Manage Glance as a macOS LaunchAgent: build it, install it, and keep it
# running in the background from login onwards.
#
# Usage: scripts/glance-service.sh <command>
#
#   install     build, validate the config, install the binary and start the service
#   update      pull the latest from GitHub, then rebuild and restart
#   restart     rebuild, re-validate and restart — run this after changing widget code
#   uninstall   stop the service and remove the binary and the LaunchAgent
#   status      whether the service is running, and whether it is actually serving
#   logs        follow the service output
#   build       build the binary into ./build without touching the service
#
# Set GLANCE_SERVICE_PORT to match server.port if your config overrides 18780.
#
set -euo pipefail

LABEL="com.flames31.glance"
BIN_DIR="$HOME/.local/bin"
BIN="$BIN_DIR/glance"
CONFIG_DIR="$HOME/.config/glance"
CONFIG="$CONFIG_DIR/glance.yml"
LOG_DIR="$HOME/Library/Logs/glance"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SERVICE_PORT="${GLANCE_SERVICE_PORT:-18780}"
SERVICE_URL="http://localhost:$SERVICE_PORT"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# launchd addresses a per-user service by its GUI domain, not by name alone.
DOMAIN="gui/$(id -u)"

info() { printf '\033[0;36m==>\033[0m %s\n' "$1"; }
warn() { printf '\033[0;33m!\033[0m   %s\n' "$1"; }
fail() { printf '\033[0;31mx\033[0m   %s\n' "$1" >&2; exit 1; }
ok()   { printf '\033[0;32m✓\033[0m   %s\n' "$1"; }

require_config() {
    if [ ! -f "$CONFIG" ]; then
        fail "No config at $CONFIG. Put one there first (see docs/configuration.md)."
    fi
}

build() {
    info "Building for $(uname -m)"
    (cd "$REPO_DIR" && go build -o "$REPO_DIR/build/glance" .)
    ok "Built $REPO_DIR/build/glance"
}

# Validating before (re)starting matters: KeepAlive means a bad config becomes a
# silent restart loop throttled to one attempt per 10s, with the reason buried in
# the log. Better to refuse up front.
validate() {
    require_config
    info "Validating $CONFIG"
    if ! "$REPO_DIR/build/glance" --config "$CONFIG" config:validate; then
        fail "Config is invalid — not touching the running service."
    fi
    ok "Config is valid"
}

write_plist() {
    mkdir -p "$LOG_DIR" "$(dirname "$PLIST")"

    # Every path is absolute: launchd expands no ~ and inherits none of the
    # shell environment, including PATH.
    cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>

    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
        <string>--config</string>
        <string>$CONFIG</string>
    </array>

    <key>WorkingDirectory</key>
    <string>$CONFIG_DIR</string>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <true/>

    <key>StandardOutPath</key>
    <string>$LOG_DIR/stdout.log</string>

    <key>StandardErrorPath</key>
    <string>$LOG_DIR/stderr.log</string>

    <!-- launchd starts with an empty environment. Any \${VAR} used in the
         config must be declared here or Glance will fail to start. -->
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$HOME</string>
    </dict>
</dict>
</plist>
PLIST_EOF

    ok "Wrote $PLIST"
}

is_loaded() {
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1
}

# Waits for the HTTP server rather than for launchd, which reports success as
# soon as it has forked — well before the port is listening.
wait_until_serving() {
    for _ in $(seq 1 30); do
        if curl -fsS -o /dev/null "$SERVICE_URL/" 2>/dev/null; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

cmd_install() {
    build
    validate

    mkdir -p "$BIN_DIR"
    install -m 755 "$REPO_DIR/build/glance" "$BIN"
    ok "Installed $BIN"

    if is_loaded; then
        info "Service already loaded, removing it first"
        launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    fi

    write_plist

    info "Starting service"
    launchctl bootstrap "$DOMAIN" "$PLIST"
    launchctl enable "$DOMAIN/$LABEL"

    if wait_until_serving; then
        ok "Glance is running at $SERVICE_URL and will start on login"
    else
        warn "Service loaded but nothing is serving at $SERVICE_URL yet — check: $0 logs"
    fi
}

cmd_restart() {
    is_loaded || fail "Service is not installed. Run: $0 install"

    build
    validate

    install -m 755 "$REPO_DIR/build/glance" "$BIN"
    ok "Replaced $BIN"

    # Replacing the binary does nothing on its own; the running process keeps
    # executing the old image until it is restarted.
    info "Restarting service"
    launchctl kickstart -k "$DOMAIN/$LABEL"

    if wait_until_serving; then
        ok "Restarted and serving at $SERVICE_URL"
    else
        warn "Restarted but nothing is serving at $SERVICE_URL yet — check: $0 logs"
    fi
}

# Pulls whatever the daily GitHub Actions sync has already merged into the fork,
# then redeploys it. The workflow keeps the repo on GitHub current; this is what
# brings those changes to the binary actually serving the dashboard.
cmd_update() {
    cd "$REPO_DIR"

    # Pulling over uncommitted work either fails outright or entangles it with
    # the merge. Refuse early and say so, rather than half-doing it.
    if [ -n "$(git status --porcelain)" ]; then
        git status --short
        fail "Working tree is not clean. Commit or stash first."
    fi

    local before
    before="$(git rev-parse HEAD)"

    info "Pulling from $(git config --get remote.origin.url)"
    if ! git pull --ff-only; then
        fail "Pull failed. If your branch has diverged, reconcile it by hand."
    fi

    local after
    after="$(git rev-parse HEAD)"

    if [ "$before" = "$after" ]; then
        ok "Already up to date — nothing to rebuild"
        return 0
    fi

    info "Updated $(git rev-list --count "$before..$after") commit(s):"
    git log --oneline --no-decorate "$before..$after" | sed 's/^/      /'

    build

    # Upstream changes reach this repo through the sync workflow, so the code
    # being built is not necessarily code anyone has run locally. Test before
    # replacing a working binary.
    info "Running tests"
    if ! go test ./... >/dev/null; then
        fail "Tests fail on the updated code — leaving the running service alone."
    fi
    ok "Tests pass"

    validate

    install -m 755 "$REPO_DIR/build/glance" "$BIN"
    ok "Replaced $BIN"

    if is_loaded; then
        info "Restarting service"
        launchctl kickstart -k "$DOMAIN/$LABEL"
        if wait_until_serving; then
            ok "Updated and serving at $SERVICE_URL"
        else
            warn "Restarted but nothing is serving at $SERVICE_URL yet — check: $0 logs"
        fi
    else
        warn "Service is not installed; binary updated only. Run: $0 install"
    fi
}

cmd_uninstall() {
    if is_loaded; then
        launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
        ok "Stopped service"
    else
        info "Service was not running"
    fi

    rm -f "$PLIST" && ok "Removed $PLIST"
    rm -f "$BIN" && ok "Removed $BIN"
    info "Left $CONFIG and $LOG_DIR alone"
}

cmd_status() {
    if ! is_loaded; then
        echo "not installed"
        exit 1
    fi

    local pid
    pid="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')"

    if [ -n "$pid" ]; then
        ok "Running (pid $pid)"
        ps -o pid,etime,%cpu,rss -p "$pid" | tail -n +1
    else
        warn "Loaded but not currently running"
    fi

    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' "$SERVICE_URL/")" || code=000
    if [ "$code" = "200" ]; then
        ok "Serving at $SERVICE_URL"
    else
        warn "Not serving at $SERVICE_URL (HTTP $code)"
    fi
}

cmd_logs() {
    mkdir -p "$LOG_DIR"
    info "Following $LOG_DIR/*.log — Ctrl-C to stop"
    tail -f "$LOG_DIR/stdout.log" "$LOG_DIR/stderr.log"
}

case "${1:-}" in
    install)   cmd_install ;;
    update)    cmd_update ;;
    restart)   cmd_restart ;;
    uninstall) cmd_uninstall ;;
    status)    cmd_status ;;
    logs)      cmd_logs ;;
    build)     build ;;
    *)
        sed -n '3,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        exit 1
        ;;
esac
