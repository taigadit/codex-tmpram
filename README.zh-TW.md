# codex-tmpram

[English](README.md) · **繁體中文**

把 OpenAI Codex 那個失控的 SQLite log 與暫存檔導向 RAM disk，**讓它們不再寫穿你的 SSD**。

> **與 OpenAI 無關。** 本專案為獨立的第三方工具，與 OpenAI 並無任何關聯，亦非其官方出品、背書或贊助。「Codex」、「OpenAI」為 OpenAI 之商標，此處引用僅為說明本工具相容的對象。

## 問題

OpenAI Codex 內建一個未修復、TRACE 等級的 SQLite logger，位置在 `~/.codex/logs_2.sqlite`。它會：

- **無視 `RUST_LOG`** —— 你關不掉、也調不低，
- **每隔約 1.7 秒就重寫同一批 page**（WAL／checkpoint 反覆刷寫，造成嚴重的寫入放大），
- 同時把 SQLite 暫存檔（`etilqs_*`）也吐進 SSD 上的 `$TMPDIR`。

實際案例顯示，光是這個 bug 就能在幾週內**寫入數十 TB**。另外還附帶一個雷：一旦 `logs_2.sqlite` 長超過約 200 MB，Codex CLI 往往會**在工作途中崩潰**。

這個 log 裡裝的是給 OpenAI 自己除錯用的、可拋棄的遙測資料 —— 對你毫無用處，而且每次重開機本來就會清空。

參考：[openai/codex#28224](https://github.com/openai/codex/issues/28224)、[#29876](https://github.com/openai/codex/issues/29876)

## 解法

這個工具會建立一個**真正的 macOS RAM disk**（`hdiutil attach ram://…`，固定磁碟名稱 `CodexTmpRam`），然後：

1. **建立 symlink**，把 `~/.codex/logs_*.sqlite` 指向 RAM disk（用萬用字元，未來 Codex 改名成 `logs_3.sqlite` 也能自動接管）。
2. **匯出 `SQLITE_TMPDIR`** 指向 RAM disk 上的 `…/tmp`，寫進你的 `~/.zshrc`，讓 Codex 的暫存溢出檔也落在 RAM。
3. 安裝一個 **LaunchAgent**，每 5 分鐘重建並重新連結 RAM disk（重開機或誤退載後會自癒），而且當 RAM disk 空間快滿時會**自動截斷 log** —— 確保 Codex 永遠不會因為空間不足而崩潰。

你的真實資料（OrbStack、瀏覽器設定檔等）**完全不會被動到**。只有 Codex 那些可拋棄的 log／暫存會被搬走，而且只搬進 RAM。

> ✅ 淨效果：對 SSD 而言，這等同於 `/dev/null`（零持久寫入）；但 Codex 看到的仍是一個功能完整的真檔案 —— 所以 SQLite 不會像你直接 symlink 到 `/dev/null` 那樣壞掉。

## 系統需求

- macOS（Apple Silicon 或 Intel）
- shell 為 `zsh`（現代 macOS 預設）
- 有足夠的可用 RAM 給你選的容量（預設 1 GB）

## 安裝

```bash
git clone https://github.com/taigadit/codex-tmpram.git
cd codex-tmpram
chmod +x codex-tmpram.sh

# 1 GB RAM disk（預設）
./codex-tmpram.sh install

# 或自選容量（單位 MB）
./codex-tmpram.sh install 512
```

也可以用一鍵安裝器，它會自動 chmod 並幫你跑完步驟：

```bash
./install.sh          # 1 GB
./install.sh 512      # 自選 MB
```

接著，照安裝程式的提示：

```bash
source ~/.zshrc        # 或直接開一個新的終端機
pkill -f codex         # 重啟 Codex，讓它重新讀取 SQLITE_TMPDIR
```

## 驗證

```bash
./codex-tmpram.sh status
```

你應該會看到 log 是一個指向 `/Volumes/CodexTmpRam/…` 的 symlink、LaunchAgent 已載入、`SQLITE_TMPDIR` 已設定。想實際看寫入是不是真的落在 RAM：

```bash
sudo fs_usage -w -f diskio | grep -E 'logs_.*sqlite|etilqs'
# 裝置欄位應該是 RAM disk 的 /dev/diskN，絕不該是 SSD 的 disk3s5
```

## 移除

```bash
./codex-tmpram.sh uninstall
source ~/.zshrc        # 清掉 SQLITE_TMPDIR
pkill -f codex
```

這會移除 LaunchAgent、`~/.zshrc` 裡的區塊、symlink，並退載 RAM disk。Codex 下次啟動時就會在 SSD 上重新建立一般的 log。

> ⚠️ 移除後，Codex 那個磨 SSD 的 logger 就會原封不動回來。在 OpenAI 修好上游 bug 之前，建議你保持安裝狀態。

### 移除最初版（開源前的舊安裝）

如果你之前裝過第一代版本（LaunchDaemon `com.osdog.codex-ramdisk`、磁碟名 `CodexRAM`），用 `uninstall-legacy.sh` 偵測並只移除那一套——它絕不會動到較新的 `CodexTmpRam`：

```bash
./uninstall-legacy.sh --check     # 只偵測，不改任何東西（不需 sudo）
sudo ./uninstall-legacy.sh        # 移除（破壞性步驟前會先問）
sudo ./uninstall-legacy.sh --yes  # 不詢問直接移除（無人值守）
```

## 它如何撐過重開機

RAM disk 在關機後會消失。LaunchAgent 的 `RunAtLoad` 會在登入時重建它，`StartInterval`（每 300 秒）持續重新檢查與重連 —— 所以就算有東西在 RAM disk 還沒準備好時就啟動，也會在幾分鐘內被修復。`~/.zshrc` 裡的匯出由 `[ -d …/tmp ]` 把關，太早開的 shell 只會單純不去設那個值，不會設成壞掉的舊值。

## RAM disk 上有什麼（全部都可拋棄）

| 檔案 | 用途 | 重開機遺失也沒關係？ |
|------|------|----------------------|
| `logs_*.sqlite`（含 `-wal`／`-shm`） | Codex TRACE 遙測 | 是 |
| `tmp/etilqs_*` | SQLite 暫存溢出檔 | 是 |

僅此而已。沒有任何應用程式資料被搬動。

## 檢查 SSD 的實際耗損

```bash
smartctl -A /dev/disk0 | grep -E 'Percentage Used|Data Units Written'
```

`Percentage Used` 是 SSD 自己回報的壽命耗損估計值。偶爾記錄一下，就能確認這套導流確實壓低了你的寫入速率。（部分 Apple Silicon 機器讀不到 SMART，屬正常現象。）

## 附加功能：量化你省下多少寫入

`codex-tmpram-stats.sh` 會把從 SSD 分流掉的寫入量記進 CSV，並產生一個一鍵開啟的 HTML 儀表板。

原理：每一個寫進 RAM disk 的 byte，本來都*會*落到 SSD（含 WAL 反覆重寫那一份）。對 RAM disk 的寫入吞吐取樣、再依時間外推，就能得到一個持續累計的「已省下」總量 —— 並擺在你的 SMART `Percentage Used` 旁邊對照，後者應該幾乎不動。

```bash
chmod +x codex-tmpram-stats.sh

# 互動式 —— 由腳本問你要自動取樣還是手動
./codex-tmpram-stats.sh setup

# 自動取樣的開關（你的 CSV／歷史一律保留）
sudo ./codex-tmpram-stats.sh start      # 開啟（每 30 分鐘）
sudo ./codex-tmpram-stats.sh start 15   # 開啟，改每 15 分鐘
sudo ./codex-tmpram-stats.sh stop       # 關閉 —— 停止取樣，但所有資料都留著
sudo ./codex-tmpram-stats.sh toggle     # 一鍵切換開／關

# ── 或直接手動操作 ──
# 取樣一次（需要 sudo —— fs_usage 只能 root 執行）
sudo ./codex-tmpram-stats.sh sample          # 預設 20 秒視窗
sudo ./codex-tmpram-stats.sh sample 30        # 30 秒視窗

# 產生並開啟 HTML 儀表板（不需 sudo、不需網路）
./codex-tmpram-stats.sh report

# 純文字摘要（含目前開／關狀態）
./codex-tmpram-stats.sh show
```

輸出都放在 `~/.codex/tmpram-stats/`：
- `savings.csv` —— 可用 Excel／Numbers 開啟；欄位含 SMART DUW、`Percentage Used`、RAM disk MB/s，以及累計已省總量。
- `report.html` —— 自帶資料的儀表板：醒目的「已省下」數字、SMART 耗損、兩張趨勢圖。雙擊即可離線開啟。

> 已省下的數字是**估計值**（取樣視窗吞吐，外推到兩次取樣之間的間隔）。取樣越頻繁，估計越準。SMART 的 `Data Units Written` ／ `Percentage Used` 仍是真實對照的基準。

### 取樣注意事項

- **吞吐量是用 `iostat` 量的，不是 `fs_usage`。** `fs_usage` 需要控制終端（tty），在非互動的腳本裡會靜默抓不到任何東西。`iostat` 讀的是 RAM disk 整顆盤的寫入速率——而 RAM disk 上幾乎只有 Codex 的 log/temp，所以這個速率*就是*你替 SSD 擋下的寫入。
- **要在 Codex 實際工作時取樣。** 這個 logger 只在 Codex 跑任務時才狂寫；閒置時接近零。單一一次 `sample` 剛好落在閒置時段，會讀到約 0 MB/s——這是**正確的，不是 bug**。自動取樣（`start`）會在不同時段抓到忙碌與閒置，累計起來才反映真實。
- **一律用 `bash`／shebang 執行，不要 `sh script.sh`。** 腳本被當成 `sh` 呼叫時會自動 re-exec 回 bash，但最乾淨的方式是 `./codex-tmpram-stats.sh …`。
- 若先 `sudo -i` 進 root shell，CSV 會跑到 root 家目錄。建議用 `sudo ./codex-tmpram-stats.sh sample`（單行指令）讓 `$HOME` 維持你自己的帳號。

## 授權

MIT —— 詳見 [LICENSE](LICENSE)。

## 商標

「OpenAI」與「Codex」為 OpenAI 之商標。本專案為獨立專案，與 OpenAI 並無任何關聯，亦非其官方出品、背書或贊助；上述名稱僅用於指明本工具所相容的軟體。
