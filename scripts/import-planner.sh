#!/usr/bin/env bash
# Brings the Colab-trained planner to the Mac: unzip → 4-bit MLX → ready to serve.
#   scripts/import-planner.sh ~/Downloads/tappy-planner-0.8b.zip
set -euo pipefail
cd "$(dirname "$0")/.."
ZIP="${1:?usage: scripts/import-planner.sh tappy-planner-0.8b.zip}"
PY="${KEV_DIR:-$HOME/.cache/computah/kev}/.venv/bin/python"   # mlx_lm lives in Kev's environment
HF=build/planner-0.8b-hf
MLX=build/planner-0.8b-mlx
rm -rf "$HF" "$MLX"
mkdir -p "$HF"
unzip -q "$ZIP" -d "$HF"
HF_HUB_OFFLINE=1 "$PY" -m mlx_lm.convert --hf-path "$HF" --mlx-path "$MLX" -q --q-bits 4
echo "converted: $MLX ($(du -sh "$MLX" | cut -f1))"
cat <<NEXT
Serve it:   HF_HUB_OFFLINE=1 $PY -m mlx_lm.server --model $PWD/$MLX --host 127.0.0.1 --port 8012
Benchmark:  KEV_URL=http://127.0.0.1:8009 PLANNER_URL=http://127.0.0.1:8012 PLANNER_MODEL=$PWD/$MLX swift run -c release computah-sim --bench
NEXT
