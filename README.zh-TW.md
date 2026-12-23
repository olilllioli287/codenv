# codenv

[English](README.md) · 繁體中文

同時開五個 Claude Code 終端機分頁，過一小時往往就亂成一團——哪個正在跑、哪個卡在等你回答、額度還剩多少，完全看不出來。**codenv** 是一款 macOS 原生 App，用「總指揮」管理一整個專案：你只要跟總指揮對話，它會替你開聊天室、派工、收回結果；右欄隨時看得到每個聊天室在做什麼、用了多少額度。每個聊天室都是貨真價實的 Claude Code 對話，需要時也能像終端機一樣分格並排。

> **免責聲明**：codenv 為個人開發專案，與 Anthropic、OpenAI、GitHub、Google 皆無任何關聯。

<img src="docs/img/commander-layout.png" alt="codenv 總指揮版面：左欄切換專案，中間是總指揮聊天室，右欄看底下全部聊天室" width="100%">

<img src="docs/img/relation-graph.png" alt="F6 關聯圖：總指揮在中間，底下各區與聊天室圍成一圈" width="100%">

## 它解決什麼

### 專案總指揮與自動派工

- **一個專案一位「總指揮」**：在左欄點一下即可切換專案（支援 `⌃ Tab`／`⌃ ⇧ Tab` 循環切換）；右欄整合視窗／檔案／Git／歷史／看板，集中檢視專案底下所有聊天室，並支援全文搜尋歷史對話。
- **總指揮直接派工**：由總指揮幫你開聊天室、改名、換模型、傳訊息給其他聊天室並讀取回覆（透過內建的 `codenv-todo new／rename／model／send／last…`，不用另外安裝）。也能搭配 `--engine` 開啟不花 Claude 額度的 Codex、Copilot 聊天室。無人看管時每小時最多開 10 個新聊天室，超過上限的任務會進入「等你決定」。

### 額度監控、多帳號與模型偵測

- **即時額度顯示與 Claude 多帳號管理**：
  - 輸入框下方與左下角即時顯示 Claude、Codex 的 5 小時與本週剩餘額度；另附「額度衝刺」卡片，快重置時提醒你把額度用完。
  - 設定頁提供「Claude 帳號」區塊，每格聊天室都能指定帳號或手動切換帳號（複製對話並備份既有同名紀錄）。
  - 支援逐格開啟三個自動切帳開關（**每週額度用完**、**全模型 5 小時額度用完**、**當天每週用量增加 12 個百分點**；預設關閉）。符合條件時自動切換至備援帳號，並在原帳號恢復且閒置時自動切回（切換後需按「繼續」接續）。
  - 總指揮撞到 5 小時額度上限時，重置後會自動接續；每週額度上限狀態在重開 App 後也會保留。
- **模型選單自動偵測與本機外部伺服器**：
  - Codex 與 agy（Google Antigravity 的指令列版）聊天室在開 App 時及每天一次，會自動向各自程式取得可用模型與強度（設定頁「對話」可按「重新偵測」）；已選但被下架的模型會標示「已下架」。
  - 本機分頁可偵測本機的 OpenAI 相容伺服器，提供讀檔與需經確認的寫檔／改檔／執行指令，並受 Claude Code 的 `PreToolUse` hooks 與 `permissions.deny` 保護。

### 視覺化版面、終端機與聊天室控制

- **關聯圖、「區」與時間軸**：將聊天室收進巢狀的區，並透過右欄與 F6 大面板的關聯圖掌握彼此關係。在關聯圖按右鍵或點清單模式的「＋」即可直接新增聊天室；右欄時鐘分頁提供目前聊天室的訊息時間軸，點刻度就能快速跳轉。
- **浮動終端機（F5）**：不必離開聊天室就能跑指令，收起來後程式仍會在背景繼續執行。
- **聊天室操作與版面微調**：
  - 輸入 `/mcp` 可檢視各 MCP 伺服器狀態與錯誤，並針對單台重新連線。
  - 可在設定調整聊天內容寬度（640～1600 px 或滿版，預設 800 px），寬表格支援橫向捲動陰影。
  - 自己送出的訊息下方同樣有複製鍵；工作中的 agy 聊天室可按 `⌃ Enter` 插話。
  - 設定頁提供「顯示思考中的說明」開關（預設關閉）；被保留等待核准的跨聊天室訊息會顯示出來，由你親手核准或拒絕。

### 延伸工具、資源控管與安全性

- **單字學習區**：從左側圖示列開啟，採左邊聊天室、右邊單字卡的配置，支援字庫牆、正反面學習、評分鍵（`←` `↓` `→`）、熟練度預填與每日新卡規則。新卡正面出現時會自動發音（可在設定關閉），無外部來源時提供範例字庫。
- **「收工」倒數提醒**：可在側欄「人在」旁設定幾分鐘後收工。倒數期間會定時通知各聊天室收尾，並暫停自動催促與自動續做；時間到會列出尚未收好的聊天室，確認已閱後恢復。
- **省記憶體、不丟資料與安全性強化**：
  - 聊天室可選擇 MCP 完整／精簡／不載入，待命太久會自動收掉。
  - 聊天室預設不會自動收進封存（可在設定開啟，也提供取消封存與批次收納指令）。
  - 草稿、寄件匣與換模型交接皆有保護，失敗時舊資料不動；聊天畫面網頁程序當掉會自動重載。
  - 對話連結、沙盒與覆蓋既有金鑰前確認皆已加嚴，錯誤回報的機敏資訊遮罩也已補齊。

## 系統需求

- **作業系統與硬體**：macOS 14 以上、Apple Silicon（Windows 版正在開發中，之後推出）
- **必要工具**：已安裝並登入 [Claude Code](https://claude.com/claude-code)（在終端機打 `claude` 能正常使用）
- **可選搭配**：Codex CLI、GitHub Copilot CLI、本機 MLX 模型

## 安裝

1. 到 [Releases](https://github.com/olilllioli287/codenv/releases/latest) 下載 `codenv-<版本>.dmg`，將 codenv 拖進「應用程式」。
2. 本 App 使用臨時（ad-hoc）簽章、沒有 Apple 開發者簽名，因此 macOS 第一次開啟時會擋下來（macOS 15 以後按右鍵「打開」已經繞不過 Gatekeeper），請依下方步驟處理。
3. **更新後**：因為是臨時簽章，**每次換新版，macOS 都會把它當成不同的 App**——先前給過的權限（例如完整磁碟取用權限）在更新後可能要重新給一次。

### 第一次開啟（臨時簽章）

1. 將 codenv 拖進「應用程式」後先試著打開一次；macOS 會提示無法驗證這個 App（會被擋下），把訊息關掉即可。
2. 依 macOS 版本解除封鎖：
   - **macOS 15 以上**：打開「系統設定 → 隱私權與安全性」，往下捲動找到 codenv 的訊息，按「強制打開」（或「仍要打開」），再用密碼確認。
   - **macOS 14**：對 codenv 按右鍵（或 Control＋點一下）→「打開」→「打開」。
3. 或者直接在終端機執行 `xattr -cr /Applications/codenv.app`，再正常開啟。
4. 由於每個新版本在 macOS 眼中都是不同的 App，每次更新後請重複步驟 1～3。

## 如何開啟「總指揮」模式

codenv 預設為原本的樹狀左欄。想啟用總指揮介面，請依序操作：

1. 到 **設定（⌘ ,）→ 外觀 → 介面 → 左欄**，選擇「總指揮」。
2. 按左欄「總指揮」旁的 ＋（或空狀態的「新增總指揮」）。
3. 填寫名稱、選擇要管理的分組（或新建一個分組並指到資料夾），再選擇「單一專案」或「多專案」類型即可。

## 可選的輔助指令

`codenv-todo`（總指揮派工與多個 AI 共用的協作看板）、`codenv-browser`（讀瀏覽器格子的網頁內容）與 `memory-check` 均已內建在 App 裡，codenv 開啟的聊天室 `PATH` 都已帶好。若要在自己的終端機使用，請到 **設定 → 資料**，按「安裝到 ~/.local/bin」。

## 依賴你可能沒有的工具或帳號的功能

codenv 一開始是個人日常工具，因此有幾個功能會用到下載包以外的環境或程式；這些都不是使用 Claude Code 聊天的必要條件。

| 功能 | 需要什麼 | 沒有時會怎樣 |
|---|---|---|
| 多帳號 agy 額度（讀其他登入的 agy 帳號，包含放在容器裡的） | 你自己機器上的 `agy-swap` 輔助程式與容器設定。作者另將 agy 自動切帳工具獨立公開為 [agy-account-swap](https://github.com/olilllioli287/agy-account-swap)（風險自負，詳見該 repo README） | 額度卡退回只顯示你目前登入的那一個 `agy` 帳號。沒裝 `agy` 的話，agy 聊天、建議與額度都不能用（見 agy 一節） |
| 額外額度卡（DeepSeek、Qwen、NVIDIA、AI Studio、Kaggle、Groq…） | 你自己存在 macOS 鑰匙圈的 API 金鑰（在設定裡） | 有金鑰才會出現該張卡；沒有金鑰就沒有卡。少數卡還會讀 `~/.local/bin` 裡的小輔助腳本，缺少時可能沒有資料 |
| Colab 狀態 | `~/.local/bin/colab` 的官方 Colab CLI | 不顯示 Colab 狀態 |
| 命令列工具（`codenv-todo`、`codenv-browser`…） | 不用另外裝：已包在 App 裡，聊天室內可直接用 | 設定裡的「安裝命令列工具」只是在 `~/.local/bin` 多建幾個捷徑，可有可無 |
| 作者自用腳本（共用排隊鎖、審查輔助…） | 不屬於 codenv | codenv 不需要它們 |

## agy（Google Antigravity CLI）：使用前請看

agy 聊天室、灰字下一句建議、用量查詢，以及看板讓 Claude 自動派工作給 agy，都是由 codenv 呼叫 Google 的 `agy` 執行。Google 官方 FAQ（<https://antigravity.google/docs/faq/>）說明了兩件不同的事：

1. **轉用登入違反服務條款**：拿 agy 的登入去開第三方軟體（例如 Claude Code、OpenCode）屬於違反服務條款，可能被停權。codenv 沒有這樣做——它不讀、不轉用你的登入，只是呼叫官方的 `agy -p`。

   > Using third-party software, tools, or services to access Antigravity is a violation of our Terms of Service … Such actions can result in suspension or termination of your account.

2. **個人方案不支援包裝進第三方 App**：`agy -p` 原本是給「直接寫腳本和 CI」用的；把 agy 包進第三方 coding agent 或 App，在個人方案下「不支援」。**codenv 的上述功能都屬於這一類。**

   > Antigravity CLI headless mode (`agy -p`) is intended for direct scripting and CI workflows. Wrapping `agy` inside third-party coding agents or applications, or automating account rotation, is not supported under consumer plans.

> **風險說明**：這個功能**預設開啟**。當 codenv 偵測到你的 Mac 裝了 `agy` 時，會跳出一次性提醒卡片（按鈕為「知道了」和「前往設定」），寫明 codenv 用 agy 做哪些事、Google 個人方案不支援這種用法，以及關閉的位置；想關隨時可以到 **設定（⌘ ,）→ 對話 → agy** 關掉。實際狀況請自行查證相關文章與 Google 最新說明；**codenv 不保證你的帳號不會出事，風險由你自己承擔，也沒有做任何隱藏自己的處理。**

## 更新提醒

codenv 會在開啟 30 秒後檢查一次 GitHub Releases 是否有新版，之後每 24 小時檢查一次，也可以在設定裡按「檢查更新」。

- **隱私說明**：只對 `api.github.com` 送出普通請求，不帶任何使用者資料，也不帶識別碼；此功能可在設定的「自動檢查更新」關掉。
- **不會自動替換 App**：有新版時只顯示更新說明，等你按下按鈕才開啟下載頁。

## 回報問題

設定頁與選單裡都有「回報問題…」，會先產生一個回報檔（zip），再由你決定寄 email 到 codenvstudio@gmail.com、到 GitHub 開 issue，或只存成檔案；codenv 自己不會送出任何東西。回報檔**固定包含最近 3 天的事件紀錄**（`events.log`）、版本、螢幕資訊與你寫的說明；從瀏覽器格子回報時會附截圖，可以取消勾選。事件紀錄不含對話內容與完整網址，放進去之前會遮掉聊天室標題、家目錄與使用者名稱、email，以及常見的環境變數／JSON 密碼、金鑰、JWT、含帳密連線字串與多行私鑰。遮蔽不保證抓得到所有內容（例如檔名、專案名稱可能還在），公開貼出前請先打開 `events.log` 看過。

## 從原始碼編譯

```bash
git clone https://github.com/olilllioli287/codenv.git
cd codenv
./build.sh                                   # 編譯、臨時簽章、裝到 ~/Applications/codenv.app
CODENV_SIGN_IDENTITY="我的憑證" ./build.sh   # 用自己的憑證簽章（重新編譯後權限不會掉）
```

## 用到、參考的開源專案

- [Claude Code](https://github.com/anthropics/claude-code)：主角，每個聊天室都是一段 Claude Code 對話。
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)：終端機格子（MIT，放在 `vendor/`，修改處記在 `vendor/PATCHES.md`）。
- [marked](https://github.com/markedjs/marked)、[highlight.js](https://github.com/highlightjs/highlight.js)：聊天畫面的 Markdown 與程式碼上色。
- [Monaco Editor](https://github.com/microsoft/monaco-editor)：程式碼學習區的編輯器。
- [Codex CLI](https://github.com/openai/codex)、[GitHub Copilot CLI](https://github.com/github/copilot-cli)：可選的其他模型。
- [mlx-lm](https://github.com/ml-explore/mlx-lm)、[mlx-vlm](https://github.com/Blaizzy/mlx-vlm)：在 Mac 上跑本機模型。
- [tmux](https://github.com/tmux/tmux)：快捷鍵與「Session → Window → 格子」的結構，都是照 tmux 的習慣做的。
- [codenv_old](https://github.com/olilllioli287/codenv_old)：這個 App 的前身，用 vim 加 tmux 拼成的工作環境。
- [claude-code-image-shelf](https://github.com/olilllioli287/claude-code-image-shelf)：圖片標註工具，聊天室裡的圖片編輯用的就是它。

## 授權

MIT（見 `LICENSE`）。`vendor/` 和 `Resources/` 裡的第三方程式各自保留原本的授權。

