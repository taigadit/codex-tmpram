#!/usr/bin/env bash
# Re-exec under bash if started with `sh script.sh` (POSIX sh lacks features used here).
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
#
# uninstall-legacy.sh — safely remove the ORIGINAL codex-ramdisk setup
# ------------------------------------------------------------------------------------
# This removes the first-generation install (NOT the open-source codex-tmpram one):
#   • LaunchDaemon  com.osdog.codex-ramdisk   (system domain)
#   • worker script /usr/local/sbin/codex-ramdisk.sh
#   • RAM disk      /Volumes/CodexRAM
#   • symlink       ~/.codex/logs_2.sqlite -> /Volumes/CodexRAM/...
#   • SQLITE_TMPDIR set via `launchctl setenv` in the system domain
#   • logs          /var/log/codex-ramdisk*.log
#
# It detects each piece first, shows you what it found, and only removes what exists.
# It does NOT touch the newer codex-tmpram install (CodexTmpRam / LaunchAgent).
#
# Usage:
#   sudo ./uninstall-legacy.sh           # remove (asks before destructive steps)
#   sudo ./uninstall-legacy.sh --yes     # remove without prompts (for remote/headless)
#        ./uninstall-legacy.sh --check    # detect only, change nothing (no sudo needed)
#
# License: MIT
set -uo pipefail

LABEL="com.osdog.codex-ramdisk"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
WORKER="/usr/local/sbin/codex-ramdisk.sh"
VOL_NAME="CodexRAM"
MOUNT="/Volumes/${VOL_NAME}"
CODEX_DIR="${HOME}/.codex"
DB="${CODEX_DIR}/logs_2.sqlite"
LOGS=(/var/log/codex-ramdisk.log /var/log/codex-ramdisk.out.log /var/log/codex-ramdisk.err.log)

c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_red=$'\033[31m'; c_dim=$'\033[2m'; c_rst=$'\033[0m'
ok()   { printf '%s✓%s %s\n' "$c_grn" "$c_rst" "$*"; }
warn() { printf '%s!%s %s\n' "$c_yel" "$c_rst" "$*"; }
err()  { printf '%s✗%s %s\n' "$c_red" "$c_rst" "$*" >&2; }
hd()   { printf '\n%s%s%s\n' "$c_dim" "$*" "$c_rst"; }

ASSUME_YES=0; CHECK_ONLY=0
for a in "$@"; do
  case "$a" in
    --yes|-y) ASSUME_YES=1;;
    --check|-n) CHECK_ONLY=1;;
    -h|--help) sed -n '2,20p' "$0"; exit 0;;
    *) err "unknown option: $a"; exit 1;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || { err "macOS only."; exit 1; }

# ---- detection ----------------------------------------------------------------
daemon_loaded(){ launchctl print "system/${LABEL}" >/dev/null 2>&1; }
ramdisk_mounted(){ mount | grep -q " on ${MOUNT} "; }
db_is_legacy_symlink(){ [[ -L "$DB" ]] && [[ "$(readlink "$DB")" == "${MOUNT}/"* ]]; }

detect(){
  hd "── 偵測最初版安裝狀態 ─────────────────────────────"
  local found=0

  if daemon_loaded; then ok  "LaunchDaemon 已載入：${LABEL}"; found=1
  else                   warn "LaunchDaemon 未載入"; fi

  if [[ -f "$PLIST" ]]; then ok  "plist 檔存在：${PLIST}"; found=1
  else                       warn "plist 不存在"; fi

  if [[ -f "$WORKER" ]]; then ok  "worker 腳本存在：${WORKER}"; found=1
  else                        warn "worker 腳本不存在"; fi

  if ramdisk_mounted; then
    local dev; dev=$(mount | awk -v m=" on ${MOUNT} " '$0 ~ m {print $1}')
    ok  "RAM disk 已掛載：${MOUNT} (${dev})"; found=1
  else warn "RAM disk 未掛載：${MOUNT}"; fi

  if [[ -L "$DB" ]]; then
    local tgt; tgt=$(readlink "$DB")
    if [[ "$tgt" == "${MOUNT}/"* ]]; then ok "symlink 指向最初版：$(basename "$DB") -> ${tgt}"; found=1
    else warn "symlink 指向別處(非最初版,不動)：${tgt}"; fi
  elif [[ -e "$DB" ]]; then warn "logs_2.sqlite 是實體檔(已非 symlink)"
  else warn "logs_2.sqlite 不存在"; fi

  # SQLITE_TMPDIR in system domain (set via launchctl setenv)
  local sysenv; sysenv=$(launchctl getenv SQLITE_TMPDIR 2>/dev/null || true)
  if [[ -n "$sysenv" ]]; then ok "system 域 SQLITE_TMPDIR=${sysenv}"; found=1
  else warn "system 域未設 SQLITE_TMPDIR(或讀不到)"; fi

  # any manual export the old install.sh told users to add
  hd "檢查可能手動加過的 SQLITE_TMPDIR export(這支腳本不會自動刪,僅提示):"
  local hits=0 f
  for f in "${HOME}/.zshrc" "${HOME}/.zprofile" "${HOME}/.zshenv" "${HOME}/.bash_profile" "${HOME}/.bashrc" "${HOME}/.profile"; do
    if [[ -f "$f" ]] && grep -nE 'SQLITE_TMPDIR.*CodexRAM' "$f" >/dev/null 2>&1; then
      warn "  ${f}:"; grep -nE 'SQLITE_TMPDIR.*CodexRAM' "$f" | sed 's/^/      /'; hits=1
    fi
  done
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -qE 'SQLITE_TMPDIR.*CodexRAM'; then
    warn "  crontab:"; crontab -l 2>/dev/null | grep -nE 'SQLITE_TMPDIR.*CodexRAM' | sed 's/^/      /'; hits=1
  fi
  [[ $hits -eq 0 ]] && ok "  未在 shell 設定檔 / crontab 找到 CodexRAM 的手動 export"

  echo
  return $(( found == 1 ? 0 : 1 ))
}

confirm(){
  [[ $ASSUME_YES -eq 1 ]] && return 0
  printf '%s%s%s [y/N]: ' "$c_yel" "$1" "$c_rst"
  read -r r; [[ "$r" =~ ^[Yy]$ ]]
}

# ---- removal ------------------------------------------------------------------
do_remove(){
  [[ $EUID -eq 0 ]] || { err "移除需要 root,請用： sudo $0 ${ASSUME_YES:+--yes}"; exit 1; }

  detect || { ok "偵測不到最初版的任何殘留 — 無需移除。"; exit 0; }

  confirm "確定要移除上面偵測到的最初版項目嗎?" || { warn "已取消,未做任何變更。"; exit 0; }

  hd "── 開始移除 ───────────────────────────────────────"

  # 0) quiesce codex so files aren't held open
  osascript -e 'quit app "Codex"' 2>/dev/null || true
  pkill -f codex 2>/dev/null || true
  ok "已嘗試關閉 Codex(App 與 CLI)"

  # 1) stop & remove the LaunchDaemon
  if daemon_loaded || [[ -f "$PLIST" ]]; then
    launchctl bootout "system/${LABEL}" 2>/dev/null || true
    rm -f "$PLIST"
    ok "已移除 LaunchDaemon 與 plist"
  fi

  # 2) remove the worker script
  if [[ -f "$WORKER" ]]; then rm -f "$WORKER"; ok "已移除 ${WORKER}"; fi

  # 3) drop the legacy symlink (Codex will recreate a physical log on SSD next run)
  if db_is_legacy_symlink; then
    rm -f "$DB" "${DB}-wal" "${DB}-shm"
    ok "已移除指向 ${VOL_NAME} 的 symlink(logs_2.sqlite 及 -wal/-shm)"
  else
    warn "logs_2.sqlite 非最初版 symlink — 保留不動"
  fi

  # 4) clear system-domain SQLITE_TMPDIR
  launchctl unsetenv SQLITE_TMPDIR 2>/dev/null || true
  ok "已清除 system 域 SQLITE_TMPDIR(launchctl unsetenv)"

  # 5) eject the RAM disk (contents are disposable)
  if ramdisk_mounted; then
    diskutil eject "$MOUNT" >/dev/null 2>&1 \
      || diskutil unmount force "$MOUNT" >/dev/null 2>&1 || true
    if ramdisk_mounted; then warn "RAM disk 仍掛載(可能被佔用),稍後可重試 diskutil eject ${MOUNT}"
    else ok "已退載 RAM disk ${MOUNT}"; fi
  fi

  # 6) logs
  rm -f "${LOGS[@]}" 2>/dev/null || true
  ok "已清除 /var/log/codex-ramdisk*.log"

  # ---- verify ----
  hd "── 驗證 ───────────────────────────────────────────"
  local clean=1
  if daemon_loaded; then err "LaunchDaemon 仍在"; clean=0; else ok "LaunchDaemon 已移除"; fi
  if [[ -f "$PLIST" ]]; then err "plist 仍在"; clean=0; else ok "plist 已移除"; fi
  if [[ -f "$WORKER" ]]; then err "worker 仍在"; clean=0; else ok "worker 已移除"; fi
  if ramdisk_mounted; then warn "RAM disk 仍掛載"; else ok "RAM disk 已退載"; fi
  if db_is_legacy_symlink; then err "symlink 仍指向 ${VOL_NAME}"; clean=0; else ok "symlink 已清除"; fi

  echo
  if [[ $clean -eq 1 ]]; then
    ok "最初版已完整移除。"
  else
    warn "仍有殘留,請看上面標紅項目;多半是檔案被佔用,關掉 codex 後重跑即可。"
  fi

  # manual-export reminder again (we never auto-edit user rc files)
  local f hits=0
  for f in "${HOME}/.zshrc" "${HOME}/.zprofile" "${HOME}/.zshenv" "${HOME}/.bash_profile" "${HOME}/.bashrc" "${HOME}/.profile"; do
    [[ -f "$f" ]] && grep -qE 'SQLITE_TMPDIR.*CodexRAM' "$f" 2>/dev/null && { hits=1; warn "請手動刪除 ${f} 內含 CodexRAM 的 SQLITE_TMPDIR 那行"; }
  done
  command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -qE 'SQLITE_TMPDIR.*CodexRAM' && { hits=1; warn "請手動 crontab -e 刪除含 CodexRAM 的 SQLITE_TMPDIR 那行"; }

  echo
  warn "提醒:移除後 Codex 的寫穿 SSD bug 會恢復。建議接著安裝 codex-tmpram(CodexTmpRam 版):"
  printf '       ./codex-tmpram.sh install\n'
  warn "完成後請開新終端機並重啟 codex: pkill -f codex"
}

if [[ $CHECK_ONLY -eq 1 ]]; then
  if detect; then exit 0; else ok "偵測不到最初版殘留。"; exit 0; fi
fi
do_remove
