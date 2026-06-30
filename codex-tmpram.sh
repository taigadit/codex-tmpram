#!/usr/bin/env bash
# Re-exec under bash if started with `sh script.sh` (POSIX sh lacks features used here).
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
#
# codex-tmpram — Redirect OpenAI Codex's runaway SQLite log + temp files to a RAM disk
# ---------------------------------------------------------------------------------------
# OpenAI Codex ships an unpatched TRACE-level SQLite logger (~/.codex/logs_2.sqlite) that
# ignores RUST_LOG and rewrites the same pages every ~1.7s via WAL/checkpoint churn,
# burning TB/day onto your SSD. It also spills SQLite temp files (etilqs_*) into $TMPDIR.
# Once logs_2.sqlite exceeds ~200MB, Codex CLI can crash mid-session.
#
# This tool creates a real macOS RAM disk (hdiutil attach ram://) and:
#   1. symlinks ~/.codex/logs_*.sqlite  -> the RAM disk   (wildcard survives renames)
#   2. exports SQLITE_TMPDIR -> RAM disk/tmp via your ~/.zshrc (so Codex temp goes to RAM)
#   3. installs a LaunchAgent that rebuilds + self-heals the RAM disk every 5 minutes
#      and truncates the log if it ever approaches the RAM disk size limit
#
# Nothing on the RAM disk is precious — it is disposable telemetry, cleared every reboot.
# Your real data (OrbStack, browser, etc.) is never moved.
#
# Refs: github.com/openai/codex issues #28224 #29876 (logger), #27536 (temp spill)
#
# Usage:
#   ./codex-tmpram.sh install [SIZE_MB]   # default 1024
#   ./codex-tmpram.sh uninstall
#   ./codex-tmpram.sh status
#   ./codex-tmpram.sh heal                # internal: invoked by the LaunchAgent
#
# License: MIT
set -euo pipefail

# ----- fixed identifiers -------------------------------------------------------
VOL_NAME="CodexTmpRam"
MOUNT="/Volumes/${VOL_NAME}"
LABEL="com.codex-tmpram.heal"
SCRIPT_DEST="/usr/local/bin/codex-tmpram.sh"
PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
CODEX_DIR="${HOME}/.codex"
ZSHRC="${HOME}/.zshrc"
DEFAULT_SIZE_MB=1024
HEAL_INTERVAL=300                 # seconds; LaunchAgent self-heal cadence
TRUNCATE_HEADROOM_MB=200          # truncate the log when free space drops below this

# markers so we can cleanly add/remove our ~/.zshrc block
ZMARK_BEGIN="# >>> codex-tmpram >>>"
ZMARK_END="# <<< codex-tmpram <<<"

# config file remembers the chosen size for self-heal rebuilds
CONF="${CODEX_DIR}/.tmpram.conf"

c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_red=$'\033[31m'; c_dim=$'\033[2m'; c_rst=$'\033[0m'
log()  { printf '%s[codex-tmpram]%s %s\n' "$c_dim" "$c_rst" "$*"; }
ok()   { printf '%s✓%s %s\n' "$c_grn" "$c_rst" "$*"; }
warn() { printf '%s!%s %s\n' "$c_yel" "$c_rst" "$*"; }
err()  { printf '%s✗%s %s\n' "$c_red" "$c_rst" "$*" >&2; }

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || { err "macOS only (this uses hdiutil RAM disks)."; exit 1; }
}

# ----- RAM disk helpers --------------------------------------------------------

# Is our named RAM disk currently mounted?
ramdisk_mounted() { [[ -d "$MOUNT" ]] && mount | grep -q " on ${MOUNT} "; }

# Create the RAM disk (idempotent). $1 = size in MB.
create_ramdisk() {
  local size_mb="$1" sectors devnode
  if ramdisk_mounted; then
    log "RAM disk already mounted at ${MOUNT}"
    return 0
  fi
  sectors=$(( size_mb * 2048 ))                    # 1 sector = 512 bytes
  devnode=$(hdiutil attach -nomount "ram://${sectors}" | tr -d '[:space:]')
  [[ -n "$devnode" ]] || { err "hdiutil failed to allocate RAM disk"; return 1; }
  # newfs + mount with the fixed volume name; quiet, no Spotlight indexing
  diskutil erasevolume HFS+ "$VOL_NAME" "$devnode" >/dev/null
  mkdir -p "${MOUNT}/tmp"
  chmod 1777 "${MOUNT}/tmp"
  ok "RAM disk ready: ${MOUNT} (${size_mb} MB, ${devnode})"
}

# Point every ~/.codex/logs_*.sqlite at the RAM disk via symlink.
# Wildcard means a future Codex rename (logs_3.sqlite, …) is auto-adopted.
link_logs() {
  shopt -s nullglob
  local linked=0 db name target real
  # adopt existing physical logs, plus the known current name even if absent yet
  for db in "${CODEX_DIR}"/logs_*.sqlite "${CODEX_DIR}/logs_2.sqlite"; do
    name=$(basename "$db")
    target="${MOUNT}/${name}"
    # skip if already a correct symlink
    if [[ -L "$db" ]]; then
      real=$(readlink "$db" || true)
      [[ "$real" == "$target" ]] && continue
    fi
    # remove physical residue (wal/shm too) and relink
    rm -f "$db" "${db}-wal" "${db}-shm"
    ln -s "$target" "$db"
    linked=$((linked+1))
  done
  shopt -u nullglob
  [[ $linked -gt 0 ]] && ok "Linked ${linked} log file(s) -> RAM disk" || true
}

# Truncate the log if the RAM disk is getting full (keeps Codex from an ENOSPC crash).
guard_size() {
  local free_mb db
  ramdisk_mounted || return 0
  free_mb=$(df -m "$MOUNT" | awk 'NR==2{print $4}')
  if [[ -n "$free_mb" && "$free_mb" -lt "$TRUNCATE_HEADROOM_MB" ]]; then
    for db in "${MOUNT}"/logs_*.sqlite; do
      [[ -e "$db" ]] || continue
      : > "$db"; rm -f "${db}-wal" "${db}-shm"
    done
    warn "RAM disk free=${free_mb}MB < ${TRUNCATE_HEADROOM_MB}MB — truncated logs"
  fi
}

# ----- ~/.zshrc injection ------------------------------------------------------

zshrc_inject() {
  zshrc_remove_block   # idempotent: never stack duplicates
  cat >> "$ZSHRC" <<EOF
${ZMARK_BEGIN}
# Send Codex's SQLite temp spill (etilqs_*) to the RAM disk instead of the SSD.
# The RAM disk is built by the LaunchAgent (${LABEL}); guard handles boot races.
if [ -d "${MOUNT}/tmp" ]; then
  export SQLITE_TMPDIR="${MOUNT}/tmp"
fi
${ZMARK_END}
EOF
  ok "Added SQLITE_TMPDIR block to ${ZSHRC}"
}

zshrc_remove_block() {
  [[ -f "$ZSHRC" ]] || return 0
  if grep -qF "$ZMARK_BEGIN" "$ZSHRC"; then
    # delete the marked block in-place (BSD sed)
    sed -i '' "/${ZMARK_BEGIN}/,/${ZMARK_END}/d" "$ZSHRC"
    # trim any trailing blank lines we may have left
    perl -0pi -e 's/\n{3,}$/\n/' "$ZSHRC" 2>/dev/null || true
  fi
}

# ----- LaunchAgent -------------------------------------------------------------

install_agent() {
  # copy this very script to a stable path the agent can call
  cp "$0" "$SCRIPT_DEST" 2>/dev/null || sudo cp "$0" "$SCRIPT_DEST"
  chmod 755 "$SCRIPT_DEST" 2>/dev/null || sudo chmod 755 "$SCRIPT_DEST"

  mkdir -p "$(dirname "$PLIST")"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${SCRIPT_DEST}</string>
    <string>heal</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>${HEAL_INTERVAL}</integer>
  <key>StandardOutPath</key>
  <string>/tmp/${LABEL}.out.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/${LABEL}.err.log</string>
</dict>
</plist>
EOF

  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  launchctl kickstart -k "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  ok "LaunchAgent installed & loaded (${LABEL}, every ${HEAL_INTERVAL}s)"
}

remove_agent() {
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  rm -f "$PLIST"
  rm -f "$SCRIPT_DEST" 2>/dev/null || sudo rm -f "$SCRIPT_DEST" 2>/dev/null || true
  rm -f "/tmp/${LABEL}.out.log" "/tmp/${LABEL}.err.log"
  ok "LaunchAgent removed"
}

# ----- top-level commands ------------------------------------------------------

cmd_install() {
  require_macos
  local size_mb="${1:-$DEFAULT_SIZE_MB}"
  [[ "$size_mb" =~ ^[0-9]+$ ]] || { err "SIZE_MB must be a number"; exit 1; }
  [[ "$size_mb" -ge 128 ]] || { err "SIZE_MB too small; use >= 128"; exit 1; }

  log "Installing for user '${USER}' — RAM disk ${VOL_NAME} @ ${size_mb} MB"
  mkdir -p "$CODEX_DIR"
  printf 'SIZE_MB=%s\n' "$size_mb" > "$CONF"

  create_ramdisk "$size_mb"
  link_logs
  zshrc_inject
  install_agent

  echo
  ok "Done. Codex log + temp now live on the RAM disk."
  warn "Open a NEW terminal (or run: source ${ZSHRC}) so SQLITE_TMPDIR takes effect,"
  warn "then restart Codex (pkill -f codex) so it re-reads the environment."
  echo
  log "Verify with:  ./codex-tmpram.sh status"
}

cmd_uninstall() {
  require_macos
  log "Uninstalling…"

  remove_agent
  zshrc_remove_block
  ok "Removed SQLITE_TMPDIR block from ${ZSHRC}"

  # drop the symlinks; Codex will recreate physical logs on the SSD next launch
  shopt -s nullglob
  for db in "${CODEX_DIR}"/logs_*.sqlite; do
    [[ -L "$db" ]] && rm -f "$db" && log "Unlinked $(basename "$db")"
  done
  shopt -u nullglob

  # eject the RAM disk (its contents are disposable)
  if ramdisk_mounted; then
    diskutil eject "$MOUNT" >/dev/null 2>&1 || diskutil unmount force "$MOUNT" >/dev/null 2>&1 || true
    ok "RAM disk ejected"
  fi
  rm -f "$CONF"

  echo
  ok "Fully removed. Codex will write logs to the SSD again on next launch."
  warn "Restart Codex (pkill -f codex) and open a new terminal to clear SQLITE_TMPDIR."
  warn "Note: removing this re-enables Codex's SSD-burning logger (upstream bug)."
}

cmd_status() {
  require_macos
  echo "── codex-tmpram status ───────────────────────────────"
  printf 'User            : %s\n' "$USER"
  printf 'Volume / mount  : %s  ->  %s\n' "$VOL_NAME" "$MOUNT"

  if ramdisk_mounted; then
    local dev img total free used
    dev=$(mount | awk -v m=" on ${MOUNT} " '$0 ~ m {print $1}')
    img=$(hdiutil info | awk -v v="$VOL_NAME" '/image-path/{p=$0} $0 ~ v {print p}' | head -1 | sed 's/.*<string>//; s/<\/string>//')
    total=$(df -h "$MOUNT" | awk 'NR==2{print $2}')
    used=$(df -h "$MOUNT"  | awk 'NR==2{print $3}')
    free=$(df -h "$MOUNT"  | awk 'NR==2{print $4}')
    ok  "RAM disk mounted (${dev})"
    printf '  backing       : %s\n' "${img:-ram://… (RAM-backed)}"
    printf '  size          : total %s · used %s · free %s\n' "$total" "$used" "$free"
  else
    warn "RAM disk NOT mounted"
  fi

  echo "logs:"
  shopt -s nullglob
  local any=0
  for db in "${CODEX_DIR}"/logs_*.sqlite; do
    any=1
    if [[ -L "$db" ]]; then
      printf '  %s -> %s  %s\n' "$(basename "$db")" "$(readlink "$db")" "$( [[ -e "$db" ]] && echo "[live, $(stat -f%z "$db" 2>/dev/null | awk '{printf "%.1f MB", $1/1048576}')]" || echo "[dangling]")"
    else
      printf '  %s  %s(physical file — NOT redirected)%s\n' "$(basename "$db")" "$c_yel" "$c_rst"
    fi
  done
  [[ $any -eq 0 ]] && printf '  (none yet — Codex will create one on next run)\n'
  shopt -u nullglob

  printf 'zshrc block     : '
  if [[ -f "$ZSHRC" ]] && grep -qF "$ZMARK_BEGIN" "$ZSHRC"; then ok "present in ${ZSHRC}"; else warn "absent"; fi

  printf 'LaunchAgent     : '
  if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then ok "loaded (${LABEL})"; else warn "not loaded"; fi

  printf 'SQLITE_TMPDIR   : %s\n' "${SQLITE_TMPDIR:-<not set in THIS shell — open a new terminal>}"
  echo "──────────────────────────────────────────────────────"
}

# Called by the LaunchAgent every HEAL_INTERVAL seconds (and at load/boot).
cmd_heal() {
  local size_mb="$DEFAULT_SIZE_MB"
  [[ -f "$CONF" ]] && size_mb=$(awk -F= '/SIZE_MB/{print $2}' "$CONF")
  create_ramdisk "$size_mb"
  link_logs
  guard_size
}

usage() {
  cat <<EOF
codex-tmpram — keep Codex's disposable SQLite log + temp off your SSD

  install [SIZE_MB]   Create RAM disk (default ${DEFAULT_SIZE_MB} MB), link logs,
                      add SQLITE_TMPDIR to ~/.zshrc, install self-heal LaunchAgent
  uninstall           Remove everything and restore default behaviour
  status              Show current state
  heal                (internal) rebuild/relink/guard — used by the LaunchAgent

Examples:
  ./codex-tmpram.sh install          # 1 GB RAM disk
  ./codex-tmpram.sh install 512      # 512 MB
  ./codex-tmpram.sh status
  ./codex-tmpram.sh uninstall
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    install)   cmd_install "$@";;
    uninstall) cmd_uninstall;;
    status)    cmd_status;;
    heal)      cmd_heal;;
    ""|-h|--help|help) usage;;
    *) err "unknown command: $cmd"; echo; usage; exit 1;;
  esac
}
main "$@"
