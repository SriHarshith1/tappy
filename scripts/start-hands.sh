#!/usr/bin/env bash
# Starts Hands on a connected iPhone. Run after every phone restart. Hands keeps running after you unplug.
#   KEV_URL=http://<mac-ip>:8009    Kev 0.8B served from your Mac (default; scripts/serve-kev.sh)
#   TYPESAFE_API_KEY=...            optional: hosted Jev instead
#   COMPUTAH_MODEL=jev|kev|local    force a model
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .env ] && set -a && . ./.env && set +a
DEVICE="${DEVICE:-$(xcrun xctrace list devices 2>/dev/null | sed -n '/== Devices ==/,/== Simulators ==/p' | grep -m1 iPhone | sed -E 's/.*\(([0-9A-Fa-f-]+)\)$/\1/')}"
[ -n "$DEVICE" ] || { echo "No iPhone found. Connect it, unlock it, and turn on Developer Mode." >&2; exit 1; }
[ -d ComputahMobile.xcodeproj ] || xcodegen
export TEST_RUNNER_TYPESAFE_API_KEY="${TYPESAFE_API_KEY:-}"
export TEST_RUNNER_KEV_URL="${KEV_URL:-}"
export TEST_RUNNER_COMPUTAH_MODEL="${COMPUTAH_MODEL:-}"
[ -n "${KEV_URL:-}" ] || unset TEST_RUNNER_KEV_URL
# Anonymous telemetry upload (opt-in). Both must be set; see supabase/telemetry.sql.
if [ -n "${COMPUTAH_SUPABASE_URL:-}" ] && [ -n "${COMPUTAH_SUPABASE_PUBLISHABLE_KEY:-}" ]; then
  export TEST_RUNNER_COMPUTAH_SUPABASE_URL="$COMPUTAH_SUPABASE_URL"
  export TEST_RUNNER_COMPUTAH_SUPABASE_PUBLISHABLE_KEY="$COMPUTAH_SUPABASE_PUBLISHABLE_KEY"
fi
echo "Starting Hands on $DEVICE. Leave this running until you hear \"Hands is ready\", then you may unplug."
xcodebuild test -project ComputahMobile.xcodeproj -scheme Hands -destination "id=$DEVICE" \
  -allowProvisioningUpdates -only-testing:Hands/HandsRunner/testServe 2>&1 | grep --line-buffered -E "HANDS READY|error|Testing failed" || true
