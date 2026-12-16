# P3：快取管理（v0.3）

## 做了什麼

- **產物快取預設寫入**：官方 Lake 的產物快取（`~/.cache/lake` 或工具鏈目錄下的 `lake/cache`，可用 `LAKE_CACHE_DIR` 改）預設只讀不寫，要設 `enableArtifactCache` 或 `LAKE_ARTIFACT_CACHE=true` 才會存。這個 fork 改成預設寫入，同一份產物（相同的工具鏈＋原始碼＋選項）在不同專案之間直接共用。要關掉：`LAKE_ARTIFACT_CACHE=false` 或套件設定 `enableArtifactCache = false`。新增 `LAKE_ARTIFACT_CACHE=read`：照常從快取讀，但不寫入（等同官方的預設，適合只消費共用快取的 CI）。
- **工作區登記**：每次載入工作區都在 `~/.cache/lake/workspaces` 留一個小檔（檔名是路徑的雜湊，內容是路徑）。`LAKE_REGISTRY_DIR` 可改位置，設成空字串則關閉。
- **`lake cache du`**：列出產物快取、各 git 鏡像、每個登記過的工作區 `.lake` 的大小，以及已經不存在的工作區。大小用一次 `du -sk` 算出，hardlink 只算一次（算在快取）。
- **`lake cache gc [--dry-run] [--older-than=<天>]`**：
  - 忘記已經不存在的工作區；
  - git 鏡像：刪掉沒有任何現存工作區鎖定（manifest）或 checkout 的 `refs/lake/keep|rev`，再 `git gc --prune=now`；整個鏡像都沒人用就刪掉整個目錄；
  - 產物：同時符合以下條件才刪——沒有現存工作區的 build trace 提到它、沒有被 hardlink 到任何地方（連結數 1）、超過指定天數（預設 30，0 表示不限）、沒有比這更新的 mapping 提到它；被刪產物對應的 mapping 一併刪除。
  - 登記功能關閉時，鏡像與產物都略過不清（無法判斷誰在用）。

## 程式碼

- `src/lake/Lake/CLI/CacheGc.lean`：`du`、`gc`。
- `src/lake/Lake/Load/Registry.lean`：工作區登記；`Lake/Load/Workspace.lean` 的 `loadWorkspace` 呼叫它。
- `src/lake/Lake/Config/Env.lean`：`registryDir?`。
- `src/lake/Lake/Config/Monad.lean`、`Config/Workspace.lean`：產物快取預設寫入；`Config/Env.lean` 的 `artifactCacheReadOnly`（`read` 模式）。
- `src/lake/Lake/CLI/Main.lean`、`Help.lean`：`cache du`、`cache gc`、`--dry-run`、`--older-than`。
- 測試：`tests/lake/tests/cacheGc`；`tests/cache`、`tests/cacheTransfer`、`tests/env` 改成新的預設值並檢查 `read`；`tests/common.sh` 隔離測試狀態。

## 測試環境

`tests/lake/tests/common.sh` 讓每個測試用自己的暫存目錄當產物快取、git 鏡像與工作區登記（測試在 `lake env` 底下執行，會帶入使用者的設定，所以直接覆寫），並預設 `LAKE_ARTIFACT_CACHE=read`（多數測試是照官方「可讀不寫」寫的）。依賴套件設定開啟快取的測試（`cache`、`cacheTransfer`、`cacheGc`、`ltarStable`）自行 `unset`。之前沒有隔離時，一個測試寫進 `~/.cache/lake` 的產物會讓後面的測試直接從快取取得，掩蓋了真正的建置。

## 量測

兩個專案 P、Q 都依賴 batteries `v4.37.0`，各自 `import Batteries.Data.List` 與 `Batteries.Data.Array`（34 個建置工作）。先建 P，再建 Q。每次都用全新的快取、鏡像目錄。磁碟用 `du -sk cache P/.lake Q/.lake` 一次算（hardlink 不重複計算）。

| | 官方 Lake 4.37.0 | lake-plus v0.3 |
|---|---:|---:|
| P `lake build`（冷） | 9.6 s | 8.9 s |
| Q `lake build`（第二個專案） | 7.3 s，重編 34 個 | **0.4 s，只編 Q 自己 1 個** |
| P `.lake` | 50.5 MB | 3.6 MB |
| Q `.lake` | 50.5 MB | 2.7 MB |
| 共用產物快取 | — | 39.0 MB |
| 合計 | 100.9 MB | **46.4 MB** |

（lake-plus 另有 git 鏡像 4.4 MB，見 P1。）

刪掉 P 之後 `lake cache gc --older-than=0`：只移除 P 自己的 3 個產物與 1 個 mapping，Q 仍然 `All targets up-to-date`。

## 開發中發現並修正的問題

第一版的 gc 只看「連結數 1」判斷產物沒人用，結果刪掉了 Q 正在用的產物：Lake 對依賴的產物（`restoreAllArtifacts` 預設關閉）直接從快取讀，不會 hardlink 到工作區。改成先收集所有現存工作區（含其 `.lake/packages/*`）build trace 裡的產物雜湊加以保護，測試也加上這個情境。

## 限制

- 沒有登記的工作區（例如用官方 Lake 或在登記功能之前建置的）不受保護：其鏡像 commit 會被清掉（之後需要時 Lake 會重新抓），產物也可能被清掉（之後會重新建置）。
- 依賴 `du`、`find`（macOS、Linux 都有；Windows 未支援）。
- gc 期間若有其他 Lake 正在建置，可能刪到它剛要用的舊產物；建議在沒有建置進行時執行。
