#!/usr/bin/env bash
# Re-exec under bash if started with `sh install.sh` (POSIX sh lacks features used here).
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
#
# install.sh — one-shot installer for codex-tmpram
# ------------------------------------------------------------------------------------
# Makes the scripts executable, then runs the main installer interactively.
# It does NOT auto-enable the stats sampler — it points you at `setup` so you choose.
#
#   ./install.sh            # 1 GB RAM disk (default)
#   ./install.sh 512        # custom size in MB
#
# License: MIT
set -euo pipefail

[[ "$(uname -s)" == "Darwin" ]] || { echo "macOS only." >&2; exit 1; }

DIR="$(cd "$(dirname "$0")" && pwd)"
SIZE="${1:-1024}"

echo "==> chmod +x scripts"
chmod +x "${DIR}/codex-tmpram.sh" "${DIR}/codex-tmpram-stats.sh" "${DIR}/uninstall-legacy.sh" 2>/dev/null || true

echo "==> installing RAM-disk redirect (${SIZE} MB)"
"${DIR}/codex-tmpram.sh" install "$SIZE"

cat <<EOF

────────────────────────────────────────────────────────────
下一步（手動，視需要）：

1) 讓 SQLITE_TMPDIR 生效並重啟 Codex：
     source ~/.zshrc          # 或開新終端機
     pkill -f codex

2) （可選）開啟「省下多少寫入」的統計，自己選自動或手動：
     ./codex-tmpram-stats.sh setup

3) 驗證：
     ./codex-tmpram.sh status
────────────────────────────────────────────────────────────
EOF
