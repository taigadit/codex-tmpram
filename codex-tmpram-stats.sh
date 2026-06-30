#!/usr/bin/env bash
# Re-exec under bash if started with `sh script.sh` (POSIX sh lacks the bash
# features this script uses). Without this, `sh codex-tmpram-stats.sh sample`
# silently mis-runs and reports 0 MB saved.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
#
# codex-tmpram-stats — measure how much SSD write you're saving with codex-tmpram
# ------------------------------------------------------------------------------------
# Records, into a CSV you own:
#   • SMART ground truth   : Data Units Written, Percentage Used, temperature, spare
#   • System write context : SSD (disk0) write throughput in the sample window
#   • The "savings"        : write throughput hitting the RAM disk = bytes that would
#                            otherwise have burned your SSD (WAL rewrites included)
#
# A periodic `sample` extrapolates each window over the elapsed interval and accumulates
# a running "saved" total. `report` turns the CSV into a self-contained HTML dashboard
# you can just double-click — no internet, no dependencies.
#
# Usage:
#   sudo ./codex-tmpram-stats.sh sample [WINDOW_S]   # one measurement (default 20s)
#        ./codex-tmpram-stats.sh report              # build HTML from the CSV
#        ./codex-tmpram-stats.sh show                # quick text summary
#   sudo ./codex-tmpram-stats.sh install-timer [MIN] # auto-sample every MIN min (default 30)
#        ./codex-tmpram-stats.sh uninstall-timer
#
# fs_usage needs root, so `sample` / the timer run under sudo. `report`/`show` don't.
#
# License: MIT
set -euo pipefail

VOL_NAME="CodexTmpRam"
MOUNT="/Volumes/${VOL_NAME}"
SSD_DEV="disk0"                       # internal SSD for SMART + iostat context
DATA_DIR="${HOME}/.codex/tmpram-stats"
CSV="${DATA_DIR}/savings.csv"
HTML="${DATA_DIR}/report.html"
DEFAULT_WINDOW=20
TIMER_LABEL="com.codex-tmpram.stats"
TIMER_PLIST="/Library/LaunchDaemons/${TIMER_LABEL}.plist"
STATS_DEST="/usr/local/bin/codex-tmpram-stats.sh"

CSV_HEADER="iso_time,epoch,smart_duw_units,smart_duw_tb,smart_pct_used,smart_temp_c,smart_avail_spare_pct,window_s,ssd_write_mb_window,ram_dev,ram_used_mb,ram_write_mbps,interval_s,saved_mb_interval,saved_mb_cumulative"

c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_red=$'\033[31m'; c_dim=$'\033[2m'; c_rst=$'\033[0m'
ok()   { printf '%s✓%s %s\n' "$c_grn" "$c_rst" "$*"; }
warn() { printf '%s!%s %s\n' "$c_yel" "$c_rst" "$*"; }
err()  { printf '%s✗%s %s\n' "$c_red" "$c_rst" "$*" >&2; }
log()  { printf '%s[stats]%s %s\n' "$c_dim" "$c_rst" "$*"; }

require_macos(){ [[ "$(uname -s)" == "Darwin" ]] || { err "macOS only."; exit 1; }; }
need_root(){ [[ $EUID -eq 0 ]] || { err "this needs root (fs_usage). Re-run with: sudo $0 $*"; exit 1; }; }

ram_devnode(){ mount | awk -v m=" on ${MOUNT} " '$0 ~ m {print $1}'; }   # e.g. /dev/disk4

# ---- SMART read (best-effort; Apple Silicon may not expose it) ----------------
read_smart(){
  # echoes: DUW_UNITS,DUW_TB,PCT_USED,TEMP_C,SPARE_PCT   (blanks if unavailable)
  # sudo runs with a minimal PATH that usually excludes Homebrew, so locate smartctl
  # explicitly instead of relying on `command -v`.
  local sc="" p out duw pct temp spare tb
  for p in /opt/homebrew/bin/smartctl /usr/local/bin/smartctl /usr/sbin/smartctl /sbin/smartctl smartctl; do
    if [[ -x "$p" ]] || command -v "$p" >/dev/null 2>&1; then sc="$p"; break; fi
  done
  [[ -n "$sc" ]] || { echo ",,,,"; return; }
  out=$("$sc" -A "/dev/${SSD_DEV}" 2>/dev/null || true)
  [[ -z "$out" ]] && { echo ",,,,"; return; }
  # "Data Units Written: 254,877,793 [130 TB]" — take only the part BEFORE '[' for the
  # raw unit count, else the bracketed "130" gets concatenated onto it.
  duw=$(printf '%s\n' "$out"  | awk -F: '/Data Units Written/{sub(/\[.*/,"",$2); gsub(/[^0-9]/,"",$2); print $2}')
  tb=$(printf '%s\n'  "$out"  | awk -F'[][]' '/Data Units Written/{print $2}' | tr -d ' ')
  pct=$(printf '%s\n' "$out"  | awk -F: '/Percentage Used/{gsub(/[^0-9]/,"",$2);print $2}')
  temp=$(printf '%s\n' "$out" | awk -F: '/Temperature:/{gsub(/[^0-9]/,"",$2);print $2; exit}')
  spare=$(printf '%s\n' "$out"| awk -F: '/Available Spare:/{gsub(/[^0-9]/,"",$2);print $2; exit}')
  echo "${duw:-},${tb:-},${pct:-},${temp:-},${spare:-}"
}

# ---- one sampling pass --------------------------------------------------------
do_sample(){
  require_macos; need_root sample
  mkdir -p "$DATA_DIR"; chown "$(stat -f%Su "$HOME")" "$DATA_DIR" 2>/dev/null || true
  [[ -f "$CSV" ]] || echo "$CSV_HEADER" > "$CSV"

  local window="${1:-$DEFAULT_WINDOW}" rdev now iso smart
  rdev=$(ram_devnode)
  now=$(date +%s); iso=$(date -u +%FT%TZ)

  if [[ -z "$rdev" ]]; then
    warn "RAM disk not mounted — recording zero-savings row."
  fi

  # Measure write throughput with iostat (NOT fs_usage): fs_usage needs a controlling
  # tty and silently captures nothing from a non-interactive script — that was the cause
  # of the earlier 0 readings. iostat needs no tty and no background process. The RAM
  # disk holds essentially only Codex's log/temp, so its whole-device throughput ≈ the
  # writes diverted from the SSD.
  #
  # iostat's first sample is a since-boot average; later samples are per-interval. We
  # take 3 samples and use the LAST (most current) line. The SSD context column is
  # best-effort: some macOS iostat builds reject certain disk names, so if adding the
  # SSD makes iostat fail we fall back to measuring the RAM disk alone (SMART already
  # provides the SSD ground-truth anyway).
  local rbase ssd_short ram_mbps_io ssd_mbps_io have_ssd=0
  rbase="${rdev#/dev/}"; rbase="${rbase%s[0-9]*}"     # diskN (short name, no slice)
  ssd_short="${SSD_DEV#/dev/}"

  local iolog="/tmp/.cttmpram_io.$$"
  ram_mbps_io=0; ssd_mbps_io=0
  if [[ -n "$rbase" ]]; then
    # try RAM + SSD together; if iostat rejects the SSD name, retry RAM only
    if iostat -d -w "$window" -c 3 "$rbase" "$ssd_short" > "$iolog" 2>/dev/null && [[ -s "$iolog" ]]; then
      have_ssd=1
    else
      iostat -d -w "$window" -c 3 "$rbase" > "$iolog" 2>/dev/null || true
    fi
    local lastline; lastline=$(awk 'NF>=3 && $1 ~ /^[0-9.]+$/{l=$0} END{print l}' "$iolog")
    ram_mbps_io=$(echo "$lastline" | awk '{print $3}'); ram_mbps_io=${ram_mbps_io:-0}
    [[ $have_ssd -eq 1 ]] && { ssd_mbps_io=$(echo "$lastline" | awk '{print $6}'); ssd_mbps_io=${ssd_mbps_io:-0}; }
  fi
  rm -f "$iolog"
  [[ "$ram_mbps_io" =~ ^[0-9.]+$ ]] || ram_mbps_io=0
  [[ "$ssd_mbps_io" =~ ^[0-9.]+$ ]] || ssd_mbps_io=0
  local ram_bytes ssd_bytes
  ram_bytes=$(awk -v m="$ram_mbps_io" -v w="$window" 'BEGIN{printf "%.0f", m*1048576*w}')
  ssd_bytes=$(awk -v m="$ssd_mbps_io" -v w="$window" 'BEGIN{printf "%.0f", m*1048576*w}')

  # throughput + extrapolation over the interval since the previous sample
  local prev_epoch prev_cum interval
  if [[ -f "$CSV" ]] && [[ $(wc -l < "$CSV") -gt 1 ]]; then
    prev_epoch=$(tail -1 "$CSV" | awk -F, '{print $2}')
    prev_cum=$(tail -1 "$CSV"   | awk -F, '{print $NF}')
  fi
  prev_epoch=${prev_epoch:-$now}; prev_cum=${prev_cum:-0}
  interval=$(( now - prev_epoch )); [[ $interval -le 0 ]] && interval=$window

  smart=$(read_smart)
  local ram_used_mb ram_mbps ssd_mb saved_mb cum
  ram_used_mb=$( [[ -n "$rdev" ]] && df -m "$MOUNT" 2>/dev/null | awk 'NR==2{print $3}' || echo 0 )
  ram_mbps=$(awk -v b="$ram_bytes" -v w="$window" 'BEGIN{printf "%.3f", b/1048576/w}')
  ssd_mb=$(awk  -v b="$ssd_bytes" 'BEGIN{printf "%.2f", b/1048576}')
  # saved over the interval = window throughput × interval seconds
  saved_mb=$(awk -v r="$ram_mbps" -v i="$interval" 'BEGIN{printf "%.2f", r*i}')
  cum=$(awk -v p="$prev_cum" -v s="$saved_mb" 'BEGIN{printf "%.2f", p+s}')

  # 11 args; $smart already holds 5 comma-separated fields, so no commas around %s for it
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$iso" "$now" "$smart" "$window" "$ssd_mb" "${rdev:-none}" \
    "$ram_used_mb" "$ram_mbps" "$interval" "$saved_mb" "$cum" >> "$CSV"

  ok "sampled ${window}s — RAM ${ram_mbps} MB/s · saved this interval ${saved_mb} MB · cumulative ${cum} MB"
  chown "$(stat -f%Su "$HOME")" "$CSV" 2>/dev/null || true
}

# ---- text summary -------------------------------------------------------------
do_show(){
  require_macos
  [[ -f "$CSV" ]] || { err "no data yet — run: sudo $0 sample"; exit 1; }
  awk -F, 'NR>1{last=$0} END{
    n=split(last,a,",");
    cum=a[n]; pct=a[5]; tb=a[4];
    printf "── codex-tmpram savings ───────────────────\n";
    printf "samples            : %d\n", NR-1;
    printf "cumulative saved   : %.2f MB  (%.2f GB)\n", cum, cum/1024;
    if(tb!="")  printf "SSD lifetime DUW   : %s\n", tb;
    if(pct!="") printf "SSD Percentage Used: %s%%\n", pct;
    printf "latest sample      : %s\n", a[1];
    printf "CSV                : '"$CSV"'\n";
    printf "───────────────────────────────────────────\n";
  }' "$CSV"
  if timer_loaded; then
    ok  "auto-sampling: ON   (stop with: sudo $0 stop)"
  else
    warn "auto-sampling: OFF  (start with: sudo $0 start [MIN])"
  fi
}

# ---- self-contained HTML report ----------------------------------------------
do_report(){
  require_macos
  [[ -f "$CSV" ]] || { err "no data yet — run: sudo $0 sample"; exit 1; }
  mkdir -p "$DATA_DIR"

  # embed CSV as JSON rows via awk
  local rows
  rows=$(awk -F, 'NR>1{
    gsub(/"/,"",$0);
    win = ($8==""?0:$8+0);
    ssdmbps = (win==0 ? 0 : $9/win);
    printf "%s{\"t\":\"%s\",\"e\":%s,\"duwTb\":\"%s\",\"pct\":\"%s\",\"ramMbps\":\"%s\",\"ssdMbps\":\"%.3f\",\"w\":%s,\"savedCum\":%s}",
      (c++? ",":""), $1, $2, $4, $5, ($12==""?"0":$12), ssdmbps, (win==0?"0":win), ($NF==""?"0":$NF)
  }' "$CSV")

  # Write the HTML with a QUOTED heredoc so the embedded JavaScript template literals
  # (backticks) and ${...} expressions are emitted verbatim — an unquoted heredoc makes
  # bash try to command-substitute the JS backticks, which is the crash you'd otherwise
  # hit. The only thing we need to inject is the CSV-derived JSON, so we leave a literal
  # placeholder and substitute it afterward.
  local tmphtml="${HTML}.tmp.$$"
  cat > "$tmphtml" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="zh-Hant"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>codex-tmpram · SSD 寫入節省報告</title>
<style>
  :root{--bg:#0f1115;--card:#181b22;--ink:#e7e9ee;--dim:#8b91a0;--grn:#37d39b;--blu:#5aa9ff;--line:#262a33}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--ink);
    font-family:"Noto Sans TC","PingFang TC","Helvetica Neue",Arial,sans-serif;
    -webkit-font-smoothing:antialiased;padding:32px 20px}
  .wrap{max-width:860px;margin:0 auto}
  h1{font-size:20px;font-weight:700;margin:0 0 4px}
  .sub{color:var(--dim);font-size:13px;margin-bottom:24px}
  .cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px;margin-bottom:26px}
  .card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px}
  .card .lbl{color:var(--dim);font-size:12px;margin-bottom:8px}
  .card .val{font-size:26px;font-weight:700;letter-spacing:.3px}
  .card .val.grn{color:var(--grn)} .card .val.blu{color:var(--blu)}
  .card .unit{font-size:13px;color:var(--dim);font-weight:400;margin-left:4px}
  .panel{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px;margin-bottom:18px}
  .panel h2{font-size:13px;color:var(--dim);font-weight:600;margin:0 0 14px}
  svg{width:100%;height:220px;display:block}
  .foot{color:var(--dim);font-size:12px;line-height:1.7;margin-top:8px}
  .pill{display:inline-block;background:#202531;border:1px solid var(--line);border-radius:999px;
    padding:2px 10px;font-size:12px;color:var(--dim);margin-left:8px}
  code{background:#202531;padding:1px 6px;border-radius:6px;font-size:12px}
</style></head>
<body><div class="wrap">
  <h1>codex-tmpram · SSD 寫入節省報告 <span class="pill" id="gen"></span></h1>
  <div class="sub">把 Codex 的 SQLite log 與 temp 導向 RAM disk,替你的 SSD 擋掉的寫入量。</div>
  <div class="cards">
    <div class="card"><div class="lbl">擋住 SSD 寫入佔比</div><div class="val grn" id="blockPct">–</div></div>
    <div class="card"><div class="lbl">累計替 SSD 擋下</div><div class="val grn" id="cumSaved">–</div></div>
    <div class="card"><div class="lbl">SSD 壽命已用 (SMART)</div><div class="val blu" id="pct">–</div></div>
    <div class="card"><div class="lbl">SSD 累計寫入 (DUW)</div><div class="val" id="duw">–</div></div>
    <div class="card"><div class="lbl">取樣次數</div><div class="val" id="nsamp">–</div></div>
  </div>
  <div class="panel"><h2>系統寫入分流:SSD 實際吃下 vs RAM 替你擋下(MB/s,綠線越高代表替 SSD 擋越多)</h2><svg id="chartCompare" viewBox="0 0 800 220" preserveAspectRatio="none"></svg></div>
  <div class="panel"><h2>累計節省寫入(MB,越高代表替 SSD 擋越多)</h2><svg id="chartSaved" viewBox="0 0 800 220" preserveAspectRatio="none"></svg></div>
  <div class="panel"><h2>SSD 壽命已用 %(SMART,應該幾乎不動)</h2><svg id="chartPct" viewBox="0 0 800 220" preserveAspectRatio="none"></svg></div>
  <div class="foot" id="foot"></div>
</div>
<script>
const DATA=[__ROWS_JSON__];
const fmtMB=v=> v>=1048576? (v/1048576).toFixed(2)+' <span class="unit">TB</span>'
            : v>=1024? (v/1024).toFixed(2)+' <span class="unit">GB</span>'
            : v.toFixed(1)+' <span class="unit">MB</span>';
function num(x){const n=parseFloat(x);return isFinite(n)?n:0;}

(function(){
  document.getElementById('gen').textContent='產生於 '+new Date().toLocaleString('zh-TW');
  if(!DATA.length){document.getElementById('foot').textContent='尚無資料,先執行 sudo ./codex-tmpram-stats.sh sample';return;}
  const last=DATA[DATA.length-1];

  // 擋住佔比:寫入「量」= 吞吐(MB/s) × 視窗(s),用視窗加權避免不同視窗長度失真。
  // RAM 擋下 ÷ (RAM 擋下 + SSD 實際) = 系統總寫入需求中被導離 SSD 的比例。
  let sumRam=0, sumSsd=0;
  DATA.forEach(d=>{ const w=num(d.w); sumRam+=num(d.ramMbps)*w; sumSsd+=num(d.ssdMbps)*w; });
  const blockPct = (sumRam+sumSsd)>0 ? 100*sumRam/(sumRam+sumSsd) : 0;

  document.getElementById('blockPct').innerHTML=blockPct.toFixed(0)+'<span class="unit">%</span>';
  document.getElementById('cumSaved').innerHTML=fmtMB(num(last.savedCum));
  document.getElementById('pct').innerHTML=(last.pct||'–')+'<span class="unit">%</span>';
  document.getElementById('duw').textContent=last.duwTb||'–';
  document.getElementById('nsamp').textContent=DATA.length;

  drawCompare('chartCompare', [
    {ys: DATA.map(d=>num(d.ramMbps)), color:'#37d39b', label:'RAM 擋下(codex log/temp)'},
    {ys: DATA.map(d=>num(d.ssdMbps)), color:'#5aa9ff', label:'SSD 實際寫入(其他負載)'}
  ]);
  drawLine('chartSaved', DATA.map(d=>num(d.savedCum)), '#37d39b');
  drawLine('chartPct',   DATA.map(d=>num(d.pct)),      '#5aa9ff', true);

  const first=DATA[0], days=((num(last.e)-num(first.e))/86400)||0;
  const rate = days>0 ? num(last.savedCum)/days : 0;
  document.getElementById('foot').innerHTML=
    '取樣區間:'+first.t+' → '+last.t+'　('+days.toFixed(1)+' 天)<br>'+
    '<b>擋住 SSD 寫入佔比</b> = RAM 擋下 ÷(RAM 擋下 + SSD 實際寫入):這段期間 SSD 實際吃下約 '+
    sumSsd.toFixed(0)+' MB,RAM 替它擋下約 '+sumRam.toFixed(0)+' MB,等於把約 '+blockPct.toFixed(0)+'% 的寫入需求導離 SSD。<br>'+
    '平均節省速率:約 '+ (rate>=1024?(rate/1024).toFixed(2)+' GB/天':rate.toFixed(1)+' MB/天') +
    '　·　若這些寫入沒被導開,等量寫入會直接累加到上面的 DUW 與壽命百分比。<br>'+
    '資料來源:<code>~/.codex/tmpram-stats/savings.csv</code>(可用 Excel/Numbers 開啟)。節省量為依取樣視窗吞吐外推之估計值。';
})();

function drawLine(id, ys, color, asPct){
  const svg=document.getElementById(id), W=800,H=220,P=28;
  if(ys.length===0)return;
  let max=Math.max(...ys, asPct?1:0.001), min=0;
  if(asPct) max=Math.max(max, (Math.ceil(max)+0)||1);
  const n=ys.length;
  const x=i=> P + (n<=1?0:(i*(W-2*P)/(n-1)));
  const y=v=> H-P - ((v-min)/((max-min)||1))*(H-2*P);
  let d=''; ys.forEach((v,i)=>{ d+=(i?'L':'M')+x(i).toFixed(1)+' '+y(v).toFixed(1)+' '; });
  // area
  let area=d+'L'+x(n-1).toFixed(1)+' '+(H-P)+' L'+x(0).toFixed(1)+' '+(H-P)+' Z';
  // gridlines (3)
  let grid='';
  for(let g=0; g<=3; g++){ const gy=P+g*(H-2*P)/3; const gv=max-(g*(max-min)/3);
    grid+=`<line x1="${P}" y1="${gy}" x2="${W-P}" y2="${gy}" stroke="#262a33"/>`+
          `<text x="4" y="${gy+4}" fill="#8b91a0" font-size="11">${asPct?gv.toFixed(0)+'%':(gv>=1024?(gv/1024).toFixed(0)+'G':gv.toFixed(0))}</text>`; }
  svg.innerHTML=grid+
    `<path d="${area}" fill="${color}" opacity="0.12"/>`+
    `<path d="${d}" fill="none" stroke="${color}" stroke-width="2"/>`;
}

function drawCompare(id, series){
  const svg=document.getElementById(id), W=800,H=220,P=28;
  let allY=[]; series.forEach(s=>{allY=allY.concat(s.ys);});
  if(allY.length===0)return;
  const max=Math.max(...allY,0.001), min=0;
  const n=Math.max(...series.map(s=>s.ys.length));
  const x=i=> P + (n<=1?0:(i*(W-2*P)/(n-1)));
  const y=v=> H-P - ((v-min)/((max-min)||1))*(H-2*P);
  let grid='';
  for(let g=0; g<=3; g++){ const gy=P+g*(H-2*P)/3; const gv=max-(g*(max-min)/3);
    grid+=`<line x1="${P}" y1="${gy}" x2="${W-P}" y2="${gy}" stroke="#262a33"/>`+
          `<text x="4" y="${gy+4}" fill="#8b91a0" font-size="11">${gv.toFixed(1)}</text>`; }
  let paths='';
  series.forEach(s=>{ let d='';
    s.ys.forEach((v,i)=>{ d+=(i?'L':'M')+x(i).toFixed(1)+' '+y(v).toFixed(1)+' '; });
    paths+=`<path d="${d}" fill="none" stroke="${s.color}" stroke-width="2"/>`; });
  let lg='';
  series.forEach((s,i)=>{ lg+=`<rect x="${P+i*250}" y="2" width="11" height="11" rx="2" fill="${s.color}"/>`+
        `<text x="${P+i*250+16}" y="12" fill="#8b91a0" font-size="12">${s.label}</text>`; });
  svg.innerHTML=grid+paths+lg;
}
</script></body></html>
HTMLEOF

  # inject the JSON rows in place of the placeholder (awk handles arbitrary chars safely)
  awk -v rows="$rows" '{gsub(/__ROWS_JSON__/, rows); print}' "$tmphtml" > "$HTML"
  rm -f "$tmphtml"

  chown "$(stat -f%Su "$HOME")" "$HTML" 2>/dev/null || true
  ok "report written: $HTML"
  open "$HTML" 2>/dev/null && log "opened in your browser" || log "open it with: open '$HTML'"
}

# ---- optional auto-sampling timer (root LaunchDaemon) -------------------------
do_install_timer(){
  require_macos; need_root install-timer
  local min="${1:-30}"
  cp "$0" "$STATS_DEST"; chmod 755 "$STATS_DEST"
  cat > "$TIMER_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${TIMER_LABEL}</string>
  <key>ProgramArguments</key>
  <array><string>${STATS_DEST}</string><string>sample</string><string>20</string></array>
  <key>StartInterval</key><integer>$(( min*60 ))</integer>
  <key>RunAtLoad</key><true/>
  <key>EnvironmentVariables</key><dict><key>HOME</key><string>${HOME}</string></dict>
  <key>StandardOutPath</key><string>/tmp/${TIMER_LABEL}.out.log</string>
  <key>StandardErrorPath</key><string>/tmp/${TIMER_LABEL}.err.log</string>
</dict></plist>
EOF
  launchctl bootout "system/${TIMER_LABEL}" 2>/dev/null || true
  launchctl bootstrap system "$TIMER_PLIST"
  ok "auto-sampler installed — every ${min} min (root). CSV: ${CSV}"
}
do_uninstall_timer(){
  require_macos; need_root uninstall-timer
  launchctl bootout "system/${TIMER_LABEL}" 2>/dev/null || true
  rm -f "$TIMER_PLIST" "$STATS_DEST" "/tmp/${TIMER_LABEL}.out.log" "/tmp/${TIMER_LABEL}.err.log"
  ok "auto-sampler removed (CSV kept at ${CSV})"
}

# ---- interactive setup: ask the user which sampling mode they want ------------
timer_loaded(){ launchctl print "system/${TIMER_LABEL}" >/dev/null 2>&1; }

# ---- on/off switch for auto-sampling (CSV/history always kept) ----------------
do_start(){
  require_macos
  if timer_loaded; then
    ok "auto-sampling is already ON. (change cadence with: sudo $0 start MIN)"
    # allow re-arming with a new interval if one was given
    [[ -n "${1:-}" ]] || return 0
  fi
  if [[ $EUID -ne 0 ]]; then exec sudo "$0" start "${1:-30}"; fi
  do_install_timer "${1:-30}"
  ok "auto-sampling ON"
}

do_stop(){
  require_macos
  if ! timer_loaded; then
    warn "auto-sampling is already OFF. (your CSV is untouched: ${CSV})"
    exit 0
  fi
  if [[ $EUID -ne 0 ]]; then exec sudo "$0" stop; fi
  launchctl bootout "system/${TIMER_LABEL}" 2>/dev/null || true
  rm -f "$TIMER_PLIST" "/tmp/${TIMER_LABEL}.out.log" "/tmp/${TIMER_LABEL}.err.log"
  # keep the installed helper binary; only the schedule is removed
  ok "auto-sampling OFF — schedule stopped. CSV/history kept at ${CSV}"
  log "re-enable anytime with: sudo $0 start [MIN]    ·    one-off: sudo $0 sample"
}

do_toggle(){
  require_macos
  if timer_loaded; then do_stop; else do_start "${1:-30}"; fi
}

do_setup(){
  require_macos
  # Non-interactive (piped/launchd/CI): don't hang on a prompt — just print guidance.
  if [[ ! -t 0 ]]; then
    warn "non-interactive shell — skipping prompt."
    log  "Auto mode:   sudo $0 install-timer [MIN]"
    log  "Manual mode: sudo $0 sample   (then: $0 report)"
    exit 0
  fi

  echo "── codex-tmpram-stats 設定 ──────────────────────────"
  echo "要怎麼統計「替 SSD 省下的寫入」?"
  echo
  echo "  1) 自動 — 背景每隔 N 分鐘自動取樣,CSV 自己長(適合無人值守)"
  echo "  2) 手動 — 不裝背景服務,你想看時自己執行 sample / report"
  if timer_loaded; then echo "  3) 關閉目前的自動取樣"; fi
  echo "  q) 離開,什麼都不做"
  echo
  printf "請選擇 [1/2%s/q]: " "$( timer_loaded && echo "/3" )"
  read -r choice

  case "$choice" in
    1)
      printf "每隔幾分鐘取樣一次? [預設 30]: "
      read -r mins
      mins="${mins:-30}"
      if ! [[ "$mins" =~ ^[0-9]+$ ]] || [[ "$mins" -lt 1 ]]; then
        err "間隔需為正整數分鐘"; exit 1
      fi
      if [[ $EUID -ne 0 ]]; then
        warn "安裝自動排程需要 root,將以 sudo 重新執行…"
        exec sudo "$0" install-timer "$mins"
      fi
      do_install_timer "$mins"
      echo
      ok "已設為自動模式,每 ${mins} 分鐘取樣。隨時用『$0 report』看儀表板。"
      ;;
    2)
      # if an auto timer is already running, offer to stop it so "manual" is truly manual
      if timer_loaded; then
        printf "偵測到已有自動取樣在跑,要停掉改成純手動嗎? [y/N]: "
        read -r yn
        if [[ "$yn" =~ ^[Yy]$ ]]; then
          if [[ $EUID -ne 0 ]]; then exec sudo "$0" uninstall-timer; fi
          do_uninstall_timer
        fi
      fi
      echo
      ok "已選手動模式。需要時這樣用:"
      log "  取樣一次 : sudo $0 sample        (可加秒數,如 sample 30)"
      log "  看儀表板 :      $0 report"
      log "  文字摘要 :      $0 show"
      ;;
    3)
      if ! timer_loaded; then warn "目前沒有自動取樣在跑。"; exit 0; fi
      if [[ $EUID -ne 0 ]]; then exec sudo "$0" uninstall-timer; fi
      do_uninstall_timer
      ;;
    q|Q|"") log "未做任何變更。";;
    *) err "無效選項：$choice"; exit 1;;
  esac
}

usage(){ cat <<EOF
codex-tmpram-stats — log & visualise how much SSD write you're saving

       $0 setup                 interactive: choose auto-sampling or manual
  sudo $0 start [MIN]           turn auto-sampling ON  (every MIN min, default 30)
  sudo $0 stop                  turn auto-sampling OFF (CSV/history kept)
  sudo $0 toggle [MIN]          flip auto-sampling on/off
  sudo $0 sample [WINDOW_S]     one measurement -> CSV (default ${DEFAULT_WINDOW}s)
       $0 report                build & open a self-contained HTML dashboard
       $0 show                  quick text summary (incl. on/off state)

CSV : ${CSV}
HTML: ${HTML}

Note: 'start'/'stop' are the on/off switch; they never delete your CSV.
EOF
}

main(){
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    setup)  do_setup;;
    start)  do_start "$@";;
    stop)   do_stop;;
    toggle) do_toggle "$@";;
    sample) do_sample "$@";;
    report) do_report;;
    show)   do_show;;
    install-timer) do_install_timer "$@";;
    uninstall-timer) do_uninstall_timer;;
    ""|-h|--help|help) usage;;
    *) err "unknown command: $cmd"; echo; usage; exit 1;;
  esac
}
main "$@"
