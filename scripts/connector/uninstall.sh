#!/bin/bash
# Stops and removes the LaunchAgent and the Funnel route. Keeps passkeys,
# tokens and ~/.config/apple-events-connector.env.
set -euo pipefail
LABEL="com.ashertang.apple-events-connector"
TAILSCALE="${TAILSCALE:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
if [[ -x "$TAILSCALE" ]]; then "$TAILSCALE" funnel --https=443 off || true; fi
echo "Removed $LABEL. State kept in ~/Library/Application Support/apple-events-connector."
