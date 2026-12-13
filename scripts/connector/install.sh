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

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }
# XML-escape a value for the plist (paths may contain & < > ").
xml() { python3 -c 'import html,sys; sys.stdout.write(html.escape(sys.argv[1]))' "$1"; }
env_value() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- || true; }

# 0. Preconditions — checked before anything is changed.
NODE="$(command -v node || true)"
[[ -n "$NODE" ]] || die "node not found on PATH. Install it with: brew install node"
command -v pnpm >/dev/null || die "pnpm not found on PATH. Install it with: brew install pnpm"

TAILSCALE="${TAILSCALE:-}"
if [[ -z "$TAILSCALE" ]]; then
  if [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then
    TAILSCALE=/Applications/Tailscale.app/Contents/MacOS/Tailscale
  else
    TAILSCALE="$(command -v tailscale || true)"
  fi
fi
[[ -n "$TAILSCALE" && -x "$TAILSCALE" ]] ||
  die "Tailscale CLI not found (set TAILSCALE=/path/to/tailscale). Funnel is required for Claude to reach the connector."
TS_STATE="$("$TAILSCALE" status --json 2>/dev/null |
  python3 -c 'import json,sys; print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null || true)"
[[ "$TS_STATE" == "Running" ]] ||
  die "Tailscale is not connected (state: ${TS_STATE:-unknown}). Open the Tailscale app and log in, then re-run."

# 1. Config file (kept across reinstalls).
if [[ ! -f "$ENV_FILE" ]]; then
  PUBLIC_URL="${1:-}"
  if [[ -z "$PUBLIC_URL" ]]; then
    DNS="$("$TAILSCALE" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
    PUBLIC_URL="https://$DNS"
  fi
  mkdir -p "$(dirname "$ENV_FILE")"
  (
    umask 077
    cat > "$ENV_FILE" <<ENV
# Apple Events Connector configuration (read by the LaunchAgent and admin CLI)
CONNECTOR_PUBLIC_URL=$PUBLIC_URL
CONNECTOR_PORT=3030
ENV
  )
  say "Wrote $ENV_FILE"
else
  say "Using existing $ENV_FILE"
fi
PORT="$(env_value CONNECTOR_PORT)"
PORT="${PORT:-3030}"
PUBLIC_URL="$(env_value CONNECTOR_PUBLIC_URL)"
[[ -n "$PUBLIC_URL" ]] || die "CONNECTOR_PUBLIC_URL is missing from $ENV_FILE"

# 2. Build TypeScript into a fresh directory and swap it in only on success,
#    so a failed build never leaves the running agent without code.
#    bin/event is left untouched on purpose: rebuilding it changes its code
#    signature and can invalidate macOS Calendar/Reminders permission grants.
say "Building"
cd "$REPO"
pnpm install --frozen-lockfile >/dev/null
rm -rf dist.new
pnpm exec tsc -p tsconfig.build.json --outDir dist.new
rm -rf dist.old
[[ -d dist ]] && mv dist dist.old
mv dist.new dist
rm -rf dist.old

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
    <string>$(xml "$NODE")</string>
    <string>$(xml "$REPO/dist/http/main.js")</string>
  </array>
  <key>WorkingDirectory</key><string>$(xml "$REPO")</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>NODE_ENV</key><string>production</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$(xml "$LOG")</string>
  <key>StandardErrorPath</key><string>$(xml "$LOG")</string>
</dict>
</plist>
PLIST
plutil -lint "$PLIST" >/dev/null || die "Generated plist is invalid: $PLIST"

# bootout is asynchronous; bootstrapping before the old job is gone fails
# with "Bootstrap failed: 5: Input/output error". Wait for the old process to
# exit too, so the health check below is answered by the new one.
OLD_PID="$(launchctl print "gui/$UID/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}' || true)"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
for _ in $(seq 1 50); do
  if ! launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1 &&
    { [[ -z "$OLD_PID" ]] || ! kill -0 "$OLD_PID" 2>/dev/null; }; then
    break
  fi
  sleep 0.2
done
launchctl bootstrap "gui/$UID" "$PLIST"

for _ in $(seq 1 20); do
  curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break
  sleep 0.5
done
curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null || die "Connector did not start; see $LOG"
say "Connector is up on 127.0.0.1:$PORT"

# 4. Tailscale Funnel (persists across reboots). `tailscale funnel` blocks
#    forever when Funnel is not enabled for the tailnet, so check first.
if ! "$TAILSCALE" status --json | python3 -c 'import json,sys; s=json.load(sys.stdin)["Self"]; sys.exit(0 if any(k == "funnel" or k.endswith("/funnel") for k in (s.get("CapMap") or {})) else 1)'; then
  die "Funnel is not enabled for this tailnet. Run: \"$TAILSCALE\" funnel $PORT  and open the link it prints, then re-run this script."
fi
# Capture output first: grep -q/-m1 exits early, and under pipefail the
# writer's SIGPIPE would make the whole pipeline look like a failure.
FUNNEL_STATUS="$("$TAILSCALE" funnel status 2>/dev/null || true)"
if [[ "$FUNNEL_STATUS" == *"127.0.0.1:$PORT"* ]]; then
  say "Funnel already routes to port $PORT"
elif ! "$TAILSCALE" funnel --bg "$PORT" >/dev/null 2>&1; then
  # The Mac app only lets admins/operators change serve config.
  die "Could not configure Funnel (needs an admin account). From an admin account run once:
  sudo \"$TAILSCALE\" funnel --bg $PORT"
fi
FUNNEL_STATUS="$("$TAILSCALE" funnel status 2>/dev/null || true)"
FUNNEL_LINE="$(printf '%s\n' "$FUNNEL_STATUS" | grep -m1 'https://' || true)"
say "Funnel: ${FUNNEL_LINE:-on}"

say "Connector URL for Claude: ${PUBLIC_URL%/}/mcp"
say "Logs: $LOG"
