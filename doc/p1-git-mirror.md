# P1：全域 git 鏡像＋離線模式（v0.1）

## 做了什麼

官方 Lake 把每個 git 依賴各自 clone 到每個工作區的 `.lake/packages/<dep>`（`--filter=tree:0` 的部分 clone）。同一個套件在十個專案就下載十次、存十份，而且沒有離線模式：`--offline` 只對 `lake new` / `lake init` 有效。

這個 fork 改成：

- **每台機器一份鏡像**：每個遠端 repo 在 `~/.cache/lake/git/<名稱>-<url雜湊>.git` 有一份 bare 鏡像（完整物件）。`https://x/y` 與 `https://x/y.git` 共用同一份。
- **工作區借用鏡像的物件**：`.lake/packages/<dep>` 用 `git init` 建立，再寫入 `.git/objects/info/alternates` 指向鏡像。工作區裡只有 checkout 出來的檔案與 index，git 物件不重複。
- **只抓缺的**：要的 commit 已在鏡像裡就直接 checkout，不連網；不在才從遠端抓進鏡像。
- **鏡像的物件不會被 gc 掉**：抓過的 commit 記在 `refs/lake/keep/<sha>`；分支、tag 記在 `refs/lake/rev/<rev>`（最後一次抓到的 commit）。
- **離線模式**：`--offline` 擴及所有指令，或設 `LAKE_OFFLINE=1`。
  - manifest 鎖定的 commit（完整 sha）：從鏡像 checkout。
  - 分支、tag（`lake update`）：用 `refs/lake/rev` 的最後已知值，並發出警告。
  - 鏡像裡沒有：明確的錯誤，提示先在連網時跑一次。
  - Reservoir 查詢：明確的錯誤。
  - 離線時自動視同 `--no-cache`，不嘗試下載建置快取。
- **鏡像被刪掉**：偵測到 checkout 的 commit 已讀不到，就重新抓進鏡像（離線時則報錯）。
- **舊的工作區**：第一次執行時自動接上鏡像，不必刪 `.lake`。

## 設定

| 環境變數 | 作用 |
|---|---|
| `LAKE_GIT_MIRROR_DIR` | 鏡像目錄，預設 `$XDG_CACHE_HOME/lake/git` 或 `~/.cache/lake/git`；設成空字串則關閉 |
| `LAKE_GIT_MIRROR=0` | 關閉鏡像，回到每個工作區各自 clone |
| `LAKE_OFFLINE=1` | 等同 `--offline` |

本機路徑的 git 依賴（`git = "../dep"`）不經鏡像；`file://` 網址視為遠端。

## 安裝

```bash
doc/ccc-claude/install.sh          # 建置 Lake，複製 v4.37.0 工具鏈（APFS clone，不占空間），換掉 Lake
elan override set lean4-lakeplus   # 在專案裡使用；或 lake +lean4-lakeplus <指令>
```

腳本同時換掉工具鏈裡的 `lib/lean/Lake*`：`lakefile.lean` 會 import Lake 的模組，必須跟執行檔一致。

## 程式碼

- `src/lake/Lake/Util/GitMirror.lean`：鏡像目錄命名、抓取、離線解析、alternates 連結。
- `src/lake/Lake/Load/Materialize.lean`：`materializeGitRepo` 改走鏡像；離線時不連網；Reservoir 依賴離線報錯。
- `src/lake/Lake/Config/Env.lean`：`offline`、`gitMirrorDir?`，並傳給子行程（`lake env`）。
- `src/lake/Lake/CLI/Main.lean`、`Help.lean`：`--offline` 適用所有指令。
- 測試：`tests/lake/tests/gitMirror`。

## 量測

兩個專案 P、Q，都依賴 batteries、aesop、Qq（`v4.37.0`），在同一台機器上先後 `lake update --keep-toolchain`。官方 = 工具鏈內附的 Lake 4.37.0；lake-plus = 這個 fork。鏡像目錄每次從空的開始。

| | 官方 | lake-plus |
|---|---:|---:|
| P `lake update`（第一次） | 19.7 s | 15.4 s |
| Q `lake update`（第二個專案） | 17.5 s | **2.8 s** |
| P `.lake/packages` | 12.8 MB | 4.3 MB |
| Q `.lake/packages` | 12.8 MB | 4.3 MB |
| 鏡像 | — | 7.4 MB |
| 兩個專案合計 | 25.7 MB | **16.1 MB** |
| 刪掉 Q 的 `.lake` 後 `resolve-deps --offline` | 不支援離線（照樣連網重抓，20.0 s） | **0.7 s，不連網** |

N 個專案時，官方約 12.8N MB，lake-plus 約 7.4 + 4.3N MB。

另外用安裝好的 `lean4-lakeplus` 工具鏈，建一個 `lakefile.lean` 的新專案依賴 batteries，全程 `--offline` 完成 `lake update` 與 `lake build`，執行結果正確。

## 限制與後續

- 鏡像存完整物件。小套件比官方的部分 clone 還小（上表 7.4 MB 對 12.8 MB），但 mathlib 這類歷史很長的 repo，鏡像可能比單一部分 clone 大，還沒量測。之後可考慮讓鏡像也用 partial clone 並在鏡像端補齊 checkout 所需的物件。
- 每個工作區仍有一份 checkout 出來的檔案（約 4.3 MB／專案）。之後可用 APFS clone 或 hardlink 共用。
- 多個 Lake 同時抓同一個鏡像時靠 git 自己的 ref 鎖，沒有另外加鎖。
- 離線時 tag 也會出現「使用最後已知 commit」的警告，因為 tag 也可能被移動。
- `lake cache get` 等其他網路指令在離線時尚未一律攔下（建置快取下載已因 `--no-cache` 關閉）。
- 鏡像的清理（gc）留到 P3。
