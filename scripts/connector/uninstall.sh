#!/bin/bash
# Stops and removes the LaunchAgent and this connector's Funnel route. Keeps
# passkeys, tokens and ~/.config/apple-events-connector.env.
set -euo pipefail
LABEL="com.ashertang.apple-events-connector"
ENV_FILE="$HOME/.config/apple-events-connector.env"
TAILSCALE="${TAILSCALE:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
[[ -x "$TAILSCALE" ]] || TAILSCALE="$(command -v tailscale || true)"

PORT="$(grep -E '^CONNECTOR_PORT=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
PORT="${PORT:-3030}"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
echo "Removed LaunchAgent $LABEL."

# Remove the Funnel route only when port 443 serves nothing but this
# connector; never touch other serve/funnel configuration.
if [[ -n "$TAILSCALE" ]]; then
  VERDICT="$("$TAILSCALE" serve status --json 2>/dev/null | python3 -c '
import json, sys
port = sys.argv[1]
try:
    cfg = json.load(sys.stdin)
except ValueError:
    print("none"); sys.exit()
web = {k: v for k, v in (cfg.get("Web") or {}).items() if k.endswith(":443")}
handlers = [h for site in web.values() for h in (site.get("Handlers") or {}).values()]
ours = [h for h in handlers if h.get("Proxy") in (f"http://127.0.0.1:{port}", f"http://localhost:{port}")]
print("none" if not ours else "only" if len(ours) == len(handlers) and len(web) == 1 else "shared")
' "$PORT")"
  case "$VERDICT" in
    none) echo "No Funnel route for this connector." ;;
    only)
      if "$TAILSCALE" funnel --https=443 off >/dev/null 2>&1; then
        echo "Removed the Funnel route on 443."
      else
        echo "Could not remove the Funnel route (needs an admin account). From an admin account run:" >&2
        echo "  sudo \"$TAILSCALE\" funnel --https=443 off" >&2
      fi
      ;;
    *)
      echo "Port 443 also serves other routes; left Funnel untouched. Remove this connector's route by hand:" >&2
      echo "  \"$TAILSCALE\" serve status" >&2
      ;;
  esac
fi
echo "State kept in ~/Library/Application Support/apple-events-connector."
