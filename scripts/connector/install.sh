#!/bin/bash
# Installs (or reinstalls) the remote connector as a per-user LaunchAgent and
# exposes it through Tailscale Funnel.
#
#   scripts/connector/install.sh [https://your-machine.your-tailnet.ts.net]
#
# Safe to re-run after `git pull`: rebuilds TypeScript and restarts the agent.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LABEL="com.ashertang.apple-events-connector"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/apple-events-connector.log"
ENV_FILE="$HOME/.config/apple-events-connector.env"
TAILSCALE="${TAILSCALE:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
NODE="$(command -v node)"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }

# 1. Config file (kept across reinstalls).
if [[ ! -f "$ENV_FILE" ]]; then
  PUBLIC_URL="${1:-}"
  if [[ -z "$PUBLIC_URL" && -x "$TAILSCALE" ]]; then
    DNS="$("$TAILSCALE" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
    PUBLIC_URL="https://$DNS"
  fi
  [[ -n "$PUBLIC_URL" ]] || { echo "Pass the public https URL as the first argument." >&2; exit 1; }
  mkdir -p "$(dirname "$ENV_FILE")"
  umask 077
  cat > "$ENV_FILE" <<ENV
# Apple Events Connector configuration (read by the LaunchAgent and admin CLI)
CONNECTOR_PUBLIC_URL=$PUBLIC_URL
CONNECTOR_PORT=3030
ENV
  say "Wrote $ENV_FILE"
else
  say "Using existing $ENV_FILE"
fi
PORT="$(grep -E '^CONNECTOR_PORT=' "$ENV_FILE" | cut -d= -f2)"
PORT="${PORT:-3030}"

# 2. Build TypeScript only. bin/event is left untouched on purpose: rebuilding
#    it changes its code signature and can invalidate macOS Calendar/Reminders
#    permission grants.
say "Building"
cd "$REPO"
pnpm install --frozen-lockfile >/dev/null
pnpm run clean >/dev/null
pnpm run build:ts >/dev/null

# 3. LaunchAgent.
say "Installing LaunchAgent $LABEL"
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$NODE</string>
    <string>$REPO/dist/http/main.js</string>
  </array>
  <key>WorkingDirectory</key><string>$REPO</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>NODE_ENV</key><string>production</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
# bootout is asynchronous; bootstrapping before the old job is gone fails
# with "Bootstrap failed: 5: Input/output error".
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
for _ in $(seq 1 50); do
  launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1 || break
  sleep 0.2
done
launchctl bootstrap "gui/$UID" "$PLIST"

for _ in $(seq 1 20); do
  curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break
  sleep 0.5
done
curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null || { echo "Connector did not start; see $LOG" >&2; exit 1; }
say "Connector is up on 127.0.0.1:$PORT"

# 4. Tailscale Funnel (persists across reboots).
#    `tailscale funnel` blocks forever when Funnel is not enabled for the
#    tailnet, so check the node capability first.
if [[ -x "$TAILSCALE" ]]; then
  if "$TAILSCALE" status --json | python3 -c 'import json,sys; s=json.load(sys.stdin)["Self"]; sys.exit(0 if any(k == "funnel" or k.endswith("/funnel") for k in (s.get("CapMap") or {})) else 1)'; then
    if "$TAILSCALE" funnel status 2>/dev/null | grep -q "127.0.0.1:$PORT"; then
      say "Funnel already routes to port $PORT"
    elif ! "$TAILSCALE" funnel --bg "$PORT" >/dev/null 2>&1; then
      # The Mac app only lets admins/operators change serve config.
      echo "Could not configure Funnel (needs admin rights). Run once:" >&2
      echo "  sudo \"$TAILSCALE\" funnel --bg $PORT" >&2
      exit 1
    fi
    say "Funnel: $("$TAILSCALE" funnel status 2>/dev/null | grep -m1 https)"
  else
    echo "Funnel is not enabled for this tailnet yet. Enable it (and HTTPS certificates) at" >&2
    echo "  https://login.tailscale.com/admin/acls  (or run: $TAILSCALE funnel $PORT  and open the link it prints)" >&2
    echo "then re-run this script." >&2
    exit 1
  fi
fi

PUBLIC_URL="$(grep -E '^CONNECTOR_PUBLIC_URL=' "$ENV_FILE" | cut -d= -f2)"
say "Connector URL for Claude: ${PUBLIC_URL%/}/mcp"
say "Logs: $LOG"
