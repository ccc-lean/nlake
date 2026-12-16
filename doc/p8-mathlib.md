# P8：Mathlib 實戰驗證與可攜性（v0.8）

## 量測

Mathlib v4.37.0（從使用者的 mathlib checkout 用 `git clone --shared` 複製，不動原 checkout），再建兩個依賴 Mathlib 的專案 P、Q（各 `import Mathlib.Data.Nat.Prime.Basic` 並證明 `Nat.Prime 7`）。每種 Lake 用各自獨立的快取目錄。機器：MacBook（Apple Silicon，8 GB），網路很慢且不穩（每批幾 KB/s，量測期間斷線兩次）；時間大多受網路左右，僅供參考。腳本：scratchpad 的 `m8.sh`（未入庫）。

| 步驟 | 官方 Lake | lake-plus |
|---|---|---|
| mathlib：`lake exe cache get`（下載 9211 個檔） | 972 s | 1140 s（網路） |
| P：`lake update`（取得 Mathlib 與 8 個依賴） | 259 s（完整 clone） | 788 s（淺層 fetch 進鏡像；網路更慢時） |
| P：`lake exe cache get` | 18 s | 17 s |
| Q：`lake update` | 229 s（再 clone 一次） | **55 s**（從鏡像） |
| Q：`lake exe cache get` | 20 s | 18 s |
| P、Q：`lake build` | 7–8 s | 10–11 s |
| 磁碟：mathlib＋P＋Q（同一次 `du`，硬連結只算一次） | **23.3 GB** | 22.8 GB → `lake cache gc` 後約 **8.5 GB**（見下） |

（官方 Lake 那一輪的 P、Q 測試檔少 import，建置在證明處失敗；不影響 update 與磁碟數字。）

## 發現並修正的問題

### 1. Mathlib 的 `cache get` 讓每個專案各有一份 7.5 GB

Mathlib 的快取工具自己把 `.olean` 解到每個專案的 `.lake/packages/mathlib/.lake/build`，不經過 Lake 的產物快取。lake-plus 第一次看到這些輸出時會把它們收進共用快取（硬連結），但第二個專案解出來的是另一份內容相同的檔案，Lake 只記下雜湊、不會換成連結，所以實際磁碟幾乎沒省。

**修正**：`lake cache gc` 會把「內容已在快取、但自己是獨立檔案（連結數 1）」的輸出換成指向快取的硬連結（大小也須相同）。實測 mathlib＋Q 兩個工作區：

```
linked: 64468 copies of cached artifacts in workspaces (6.8 GB freed)
```

15.44 GB → 8.51 GB，兩個工作區仍是 up to date。

### 2. `lake cache du` 少算了

`cache du` 原本把「`.hash` 指向快取中產物」的輸出一律視為硬連結而不計入，於是在上述情況回報 7.5 GB，實際是 22.8 GB。改成只有連結數大於 1 的才不計入。

### 3. 完整 clone 大套件太慢、會斷

P 第一次 `lake update` 要 clone Mathlib 的完整歷史；在這台機器的網路上跑了 36 分鐘後連線被重設而失敗（交易式 update 正確回復了原狀）。Lake 取得依賴時一律是檢出某個確切的 commit，用不到歷史。

**修正**：鏡像改為淺層 fetch（`--depth=1`），伺服器不支援時退回完整 fetch；工作區的 repo 同步鏡像的 `shallow` 檔，`git log`、`rev-list` 停在邊界而不會因缺少父 commit 而失敗。重跑時 P 的 update 在更慢的網路下 13 分鐘完成，Mathlib 鏡像只有 28 MB（官方 Lake 每個專案各 clone 一份完整歷史，約 650 MB）。

### 4. 其他

- 一次執行 `m8.sh` 的多個副本互相刪掉對方的目錄，造成像是 Lake 刪了專案的假象；查明是量測腳本的問題，不是 Lake。
- macOS arm64 的 GitHub runner 常因容量不足拿不到；release job 改為只要有平台通過測試就發佈該平台的壓縮檔。

## 可攜性：`cache du`／`gc` 不再依賴 `du`、`find`

目錄大小、找檔案、檔案年齡（以新建暫存檔的修改時間當「現在」）都改用 Lean 的 `walkDir`／`metadata` 實作，Windows 上也能用。gc 判斷產物是否還在用，改看活著的工作區的 `.trace` 與 `.hash`，不再依賴連結數。

## 程式碼

- `Lake/CLI/CacheGc.lean`：`filesUnder`、`dirKB`、`usedHashes`、`linkCopies`；移除 `du`、`find`。
- `Lake/Util/GitMirror.lean`：淺層 fetch；`link` 同步 `shallow`。
- `Lake/Load/Materialize.lean`：fetch 後重新同步 `shallow`。
- `.github/workflows/lake-plus.yml`：release 不因某平台沒有 runner 而略過。
- 測試：`tests/cacheGc`（副本換成連結）、`tests/gitMirror`（淺層 fetch 後 `rev-list`、`log`、建置正常）。
