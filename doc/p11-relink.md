# P11：建置產物一進快取就去重（v0.11）

## 問題

v0.8 的量測發現，Mathlib 的 `lake exe cache get` 會把整份建置（約 7 GB、6 萬多個檔案）解到每個專案的 `.lake/packages/mathlib/.lake/build`。lake-plus 的共用快取只存一份，但每個專案解出來的檔案都是各自的檔案，所以磁碟沒有省下來。v0.8 的 `lake cache gc` 可以事後把它們換成硬連結，但要記得跑。

## 為什麼原本不會自動連結

追了三條路徑：

1. **restore**：Lake 從快取取得模組產物時，如果 `.lake/build` 裡已經有檔案，就直接用它（`restoreArtifact`：「If `file` already exists, it is used」），即使它只是內容相同的另一份。
2. **收進快取**：`saveArtifact` 只有在快取裡還沒有這份內容時，才把本地檔案連進快取；快取已有時本地檔案維持原樣。
3. 即使修好前兩條，**下游專案的 `lake build` 只會走到它 import 到的模組**（測試專案只用到 Mathlib 約 1500 個模組），其他 7000 多個模組 Lake 根本不會碰。

第 3 點是主因：複製是 Mathlib 的快取工具做的，不經過 Lake 的建置流程。而且從檔案時間看，它多半在 `lake update` 裡發生：Mathlib 的 post-update hook 會在同一個行程裡執行 `cache get`，不經過 `lake exe` 命令。

## 做法

- `relinkCopy file cacheFile`：`file` 是自己的檔案（連結數 1）、大小與快取中的產物相同時，以「先建暫存連結再 rename」的方式換成硬連結（原子操作，不會留下半個檔案）；不支援硬連結的檔案系統就什麼都不做。
- restore（一般產物與模組產物）與收進快取時，若快取可寫，對已存在的檔案呼叫它。
- **`lake exe` 與 `lake update` 的 post-update hook 結束後**：找出各套件 `.lake/build` 底下這段期間新寫入的 `.hash` 檔（以檔案系統時間比較，避免時鐘差），把對應的輸出連到快取。有連結時印出 `linked N new files to the artifact cache (X saved)`。
- 快取唯讀（`LAKE_ARTIFACT_CACHE=read`）或停用時完全不做。

`.hash` 檔記錄的雜湊是 Lake 自己的格式；Mathlib 的快取工具解出的 `.hash` 檔與 Lake 相同，所以能直接對到快取中的產物。

## 實測（Mathlib v4.37.0＋兩個下游專案 P、Q，乾淨的快取）

| | 官方 Lake | v0.10 | v0.11 |
|---|---|---|---|
| 總磁碟用量（不跑 gc） | 23.27 GB | 21.38 GB | **8.93 GB** |
| P：`lake update` | 259 s | 96 s | 215 s |
| Q：`lake update` | 229 s | 64 s | 149 s |

`lake update` 變慢的部分是連結 64468 個檔案（每個專案約 100 秒）。這是 v0.12 要處理的。

另外，這次在沒有其他行程搶磁碟的情況下，mathlib 第一次收進快取（`lake build --no-build`）只要 31–35 秒；v0.8 記錄的 955 秒是磁碟被搶的結果，不是 Lake 慢。

## 測試

`tests/cacheRelink`：

- restore 把複本換回連結；
- 收進快取時，快取已有相同內容的檔案變成連結；
- 快取唯讀時不連結；
- `lake exe` 執行的程式重寫了輸出與 `.hash`（模擬 `cache get`）後被連結；
- post-update hook 重寫輸出後，`lake update` 把它連結。

用 v0.10 跑這個測試會失敗。
