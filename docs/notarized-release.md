# 簽章與公證的發布流程

正式版由協作者 [Nanako0129](https://github.com/Nanako0129) 用自己的 Apple Developer ID 簽章並送 Apple 公證。這個 repo 沒有任何 Apple 金鑰。

```text
推 v* 標籤
  → request-notarize.yml     確認標籤、main、版本號，把 40 碼 commit 送給簽章 repo
  → codenv-notarize：build    從這個 commit 編譯（沒有金鑰）
  → codenv-notarize：inspect  在另一台機器檢查內容、跟原始碼比對、列出差異
  → 協作者看過差異，親自核准
  → codenv-notarize：sign     簽章、公證（不執行這個 repo 的程式）
  → publish-signed.yml       重新驗簽章、公證、Team ID、版本，建立 Release
```

## 第一次設定
在這個 repo 的 Settings 設定一次：

1. **Environments** 新增 `notarize`。*Deployment branches and tags* 選 *Selected branches and tags*，加兩條：分支 `main`、標籤 `v*`。少了標籤那條，推標籤時送不出請求；少了 `main`，簽好之後發布不了。
2. 在 `notarize` 環境新增密鑰 `NOTARIZE_ACTIONS_TOKEN`：協作者提供的 fine-grained token，只能存取 `codenv-notarize`，權限只有 Actions 讀寫。不要放成 repo 層級的密鑰。
3. 新增變數 `NOTARIZE_TEAM_ID`：協作者的 Apple Team ID，10 碼。發布前會用它確認簽署者，沒設或不符就停下。
4. 變數 `NOTARIZE_PRERELEASE`：要發布測試版時才設，見下面。

5. **Rules → Rulesets** 要有一條對 `v*` 標籤生效的規則：禁止更新、刪除與強制推送，沒有人可以略過。

變數放在 repo 或 `notarize` 環境都可以；兩邊都有時，以環境的為準。

### 測試版
| `NOTARIZE_PRERELEASE` | 結果 |
|---|---|
| `true` | 發布成 GitHub 的 Pre-release，不會變成「最新版」，App 的更新檢查也不會提示 |
| 沒設、空的、`false` | 正式版 |
| 其他任何寫法（`True`、`1`、打錯字） | 停下來，不發布 |

測試完記得刪掉這個變數，不然下一版還是測試版。已經發布的版本不會因為改變數而轉換，要轉成正式版請自己到 Release 頁改。

## 發布一版
1. 先把要發布的內容推上 `main`，等 CI 通過。
2. 寫好說明檔（Markdown），執行 `./release-public.sh --tag 說明.md`，會在本機打好標籤。不在 `main`、跟 GitHub 上的 `main` 不同、兩個版本欄位不一致時會停下，不打標籤。
3. 執行它印出的 `git push` 指令，只會推標籤。
4. 等協作者核准。之後 Release 會自動建立。

標籤一旦推上去就不能改指向，也不能刪除（repo 的標籤規則會擋）；要改內容請升版號。沒收到請求時，可到 Actions → Request notarization → Run workflow，填同一個標籤重送。

### release 被取消時
一次只發布一個版本，另外最多留一個在等。同時有第三個進來時，原本在等的那個會顯示 *Cancelled*，那一版還沒發布。打開那次 *Publish signed release*，對 `release` 按重跑（Re-run job）就會接著發布，不用重新簽章。驗過的安裝檔保留 7 天，超過就改按 *Re-run all jobs*。

## 自己驗證下載的檔案
```bash
spctl --assess -vv --type open --context context:primary-signature codenv-<版本>.dmg
```
兩行都要符合：

- `source=Notarized Developer ID`：Apple 公證過。只看這行不夠，任何開發者公證過的檔案都會這樣顯示。
- `origin=Developer ID Application: …（Team ID）`：括號裡的 10 碼 Team ID 要跟 [codenv-notarize](https://github.com/Nanako0129/codenv-notarize#驗證下載的安裝檔) 公布的一樣。Team ID 會在第一個正式版發布前公布。

## 測試
```bash
python3 scripts/notarize/test_notarize.py
```

`scripts/notarize/` 裡的 `check_request.sh`、`fetch_artifact.sh`、`verify_signed.sh` 跟簽章 repo 的同名檔案內容相同；兩邊各放一份、各驗一次，改的時候要一起改。
