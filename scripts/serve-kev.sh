#!/usr/bin/env bash
# Serves Kev on your Mac for the phone to use over Wi-Fi. Needs uv and Python 3.13 (see github.com/jaredpalmer/kev).
#   MODEL=jaredpalmer/kev-0.8b (default, any Apple Silicon Mac) | jaredpalmer/kev-4b | jaredpalmer/kev-9b
set -euo pipefail
KEV_DIR="${KEV_DIR:-$HOME/.cache/computah/kev}"
[ -d "$KEV_DIR" ] || git clone https://github.com/jaredpalmer/kev.git "$KEV_DIR"
cd "$KEV_DIR"
uv sync --extra serve
IP=$(ipconfig getifaddr en0 || echo "<your-mac-ip>")
echo "In Computah > Settings choose Kev and enter: http://$IP:8009"
# Bind to the LAN so the phone can reach it. Set KEV_API_KEY to require a bearer token.
uv run --extra serve python -m kev.serve --run "${MODEL:-jaredpalmer/kev-0.8b}" --host 0.0.0.0 --port 8009
