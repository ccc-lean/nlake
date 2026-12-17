# nlake 路線圖

**使用說明見 [README.md](../README.md)。** v0.1–v0.14 是 ccc-lean/lean4 的 `lake-plus` 分支（各版文件 `p*.md` 保留當時的名稱與路徑）；v0.15 起獨立為 [ccc-lean/nlake](https://github.com/ccc-lean/nlake)。

目標：讓 Lean 的套件管理像 Cargo、uv 一樣好用：依賴只下載一次、能離線、更新不會弄壞專案、清理容易，並搭配 [rupm](https://github.com/ccc-claude-opus/rupm) 的索引做到像 `cargo publish` 的發佈流程。

## 原則

- **不背歷史包袱**：向上相容不是目標。只要能讓 Lake 更好，可以改 `lake-manifest.json` 格式、改預設值、移除舊的相容路徑與 deprecated 的 API。舊專案需要時做一次性的自動遷移，不同時維護兩套行為。
- **不追官方 master**：官方只接受 FRO 與固定貢獻者的 PR，nlake 自行發展。
- **好的行為預設開啟**：git 鏡像、產物快取寫入、交易式更新都是預設，不是選項。
- **每個階段都要能量測**：附測試、量測數據，結果寫進 `doc/`。

## 基準與工作方式

- 基準：tag `v4.37.0`（與使用者的工具鏈、ruolean 一致）。
- 工作目錄：`/Users/Shared/ccc/project/lean/nlake`，remote `origin` = `ccc-lean/nlake`。
- 結構：`Lake/`、`Lake.lean`、`LakeMain.lean`（原 lean4 的 `src/lake`）、`LeanExport/`、`test/`（原 `tests/lake`）、`scripts/`、`doc/`。
- 建置與安裝：`scripts/install.sh`（以 `bootstrap` 方式建置 Lake，產生 `.lake/build/bin/lake`，再裝成工具鏈）。
- 測試：`JOBS=3 scripts/test-all.sh`，或單一測試 `LAKE=~/.local/share/nlake/bin/lake test/run_test.sh tests/<名稱>`。要用安裝好的工具鏈跑：建置目錄裡沒有 `Init` 與 `libLake_shared`，直接用 `.lake/build/bin/lake` 會讓部分測試失敗。
- 安裝成工具鏈：`scripts/install.sh`（複製 v4.37.0 工具鏈、換掉 Lake，`elan toolchain link nlake`）。
- commit：`vX.Y-by Claude Opus 5.5: …`，從 v0.1 起，每個階段一個小版號。

## 現況（v4.37.0 的 Lake）

已經有的：

- 以內容雜湊定址的全域產物快取（`~/.cache/nlake` 或 `LAKE_CACHE_DIR`），但預設只讀不寫（`enableArtifactCache` / `LAKE_ARTIFACT_CACHE`）。
- 遠端快取：`lake cache get/put/stage/put-staged`（Reservoir 或 S3 相容端點）。
- `LAKE_PKG_URL_MAP`：手動替換套件的 git URL。
- `--offline`：只對 `lake new` / `lake init` 有效。

缺的：

- 每個工作區的 `.lake/packages/<dep>` 都是一份獨立的 git clone（`--filter=tree:0`），專案之間不共用，沒有離線模式。
- `lake update` 直接在 `.lake/packages` 裡 checkout，最後才寫 manifest，寫入不是原子的，失敗時沒有回滾。
- `lake cache clean` 只能整個刪掉；沒有 du，沒有跨專案 gc。
- 增量建置不追蹤外部檔案與環境變數。
- Reservoir 自動從 GitHub 收錄，作者無法明確發佈版本，也沒有 semver 解析。

## P1 全域 git 鏡像＋離線模式（v0.1）✓

完成，說明與量測見 [p1-git-mirror.md](p1-git-mirror.md)。

- 鏡像：`~/.cache/nlake/git/<名稱>-<url雜湊>.git`（bare，完整物件；`LAKE_GIT_MIRROR_DIR` 可改位置）。
- `.lake/packages/<dep>` 改成 `git init`＋`objects/info/alternates` 指向鏡像，只做 checkout，不再各自從網路抓。
- 抓過的 commit 用 `refs/lake/keep/<sha>` 保住，`require` 寫的分支、tag 記在 `refs/lake/rev/<rev>`（最後一次抓到的 commit）。
- 本機路徑依賴不經鏡像；`file://` 視為遠端（方便測試）。
- 離線：`--offline` 擴及所有指令，也可設 `LAKE_OFFLINE=1`。
  - 完整 sha：直接從鏡像 checkout。
  - 分支、tag：用 `refs/lake/rev` 的最後已知值並警告。
  - Reservoir 查詢、`lake cache get` 等網路動作：明確的錯誤訊息。
- 鏡像被刪掉時偵測 alternates 失效並重抓（非離線時）。
- 既有的 `.lake/packages` clone：第一次執行時自動接上鏡像。
- 測試：`test/tests/gitMirror`（含離線情境）。
- 量測：兩個依賴同一組套件（例如 batteries）的小專案，比較 `.lake/packages` 與鏡像的總占用、第二個專案 `lake update` 的時間、斷網時能否 `lake build`。

## P2 交易式 `lake update`（v0.2）✓

完成，見 [p2-transactional-update.md](p2-transactional-update.md)。`post_update` hook 不在回滾範圍（hook 在 manifest 寫好後才執行）。

- manifest 以暫存檔＋rename 原子寫入。
- 更新前記下 manifest 與各套件的 HEAD，任何一步失敗就回滾 checkout 與 manifest。
- `.lake/update.lock` 防止兩個 update 同時執行。
- 測試：`test/tests/updateRollback`（不存在的 repo 讓 update 中途失敗，確認狀態完全還原；並行 update 等待鎖）。

## P3 快取管理（v0.3）✓

完成，見 [p3-cache-management.md](p3-cache-management.md)。gc 改以「現存工作區 build trace 提到的產物」加上連結數與時間判斷。

- 產物快取寫入預設開啟。
- 每次建置把工作區登記到 `~/.cache/nlake/workspaces`。
- `lake cache du`：產物快取、git 鏡像、各工作區 `.lake` 的占用。
- `lake cache gc`：刪掉已不存在的工作區沒用到的產物、鏡像中沒人引用的 keep ref；支援 `--dry-run`。

## P4 外部輸入追蹤（v0.4）✓

完成，見 [p4-external-inputs.md](p4-external-inputs.md)。`trackEnv` 已實作；外部檔案沿用既有的 `input_file` + `needs`（已併入模組 trace），不另加 `extraDepFiles`。

- 套件與 lib 設定加 `trackEnv`（環境變數）、`extraDepFiles`（外部檔案），納入模組 trace。
- 未設定時 trace 不變。

## P5 穩固與發佈（v0.5）✓

完成，見 [p5-stabilize.md](p5-stabilize.md)：`gc` 與建置／更新互鎖（flock）、CI（macOS＋Linux）、elan 可直接安裝的 release、跟進上游的流程。

## P6 rupm 索引與 semver 依賴（v0.6）✓

Lake 端完成，見 [p6-index.md](p6-index.md)；索引格式見 [index-format.md](index-format.md)。另加了 `lake add`、`lake outdated`、`lake tree`。rupm 端（`rupm publish`、索引 repo）尚待實作。

rupm 只做索引，不集中存放套件：原始碼留在 GitHub，rupm 記錄「哪個名稱的哪個版本在哪個 repo 的哪個 commit」。

rupm 端（在 rupm repo 實作）：

- `rupm publish` 發佈一個**版本**，不只是收錄 repo：名稱＋semver 版本＋git tag＋commit sha。
- 發佈時記下 `lean-toolchain`、依賴清單、該 tag 的 GitHub Release 有沒有預建產物。
- 索引只增不刪；撤回用 yank。tag 被 force-push 改指向時，索引偵測 commit 不符並標記。
- 提供查詢 API：某套件的所有版本、各版本的 sha、toolchain、依賴。

Lake 端（這個 fork）：

- 新的依賴來源：`require foo @ "^1.2"`（TOML：`version = "^1.2"`）從 rupm 索引解析 semver，挑跟專案 toolchain 相容的最新版。
- 解析出的 git URL＋sha 交給 P1 的鏡像抓取，照樣能離線、跨專案共用。
- manifest 記錄解析結果（名稱、版本、sha、索引來源），`lake update` 只在 semver 範圍內升級。
- 預建產物：從該版本的 GitHub Release 下載（沿用 Lake 既有的 cloud release 機制）。

## 之後的版本（不含 ruolean）

到 v0.6 功能大致齊全；接下來先讓它真的能用（發佈、索引有內容、大專案驗證），再加功能。

### P7 第一次發佈（v0.7）✓

完成，見 [p7-release.md](p7-release.md)。

- push 後讓 CI 跑通，修 Linux（`libLake_shared.so` 重新連結等）。
- `lake publish --check`：檢查 tag、sha、toolchain 一致，印出索引條目 JSON（給 rupm 用或手動 PR）。
- `lake remove <pkg>`。
- `ccc-lean/index` 放入第一批套件（batteries、aesop、Qq、plausible、ProofWidgets…）。
- 發佈 `v4.37.0-lakeplus.1`。✓（[release](https://github.com/ccc-lean/lean4/releases/tag/v4.37.0-lakeplus.1)：linux 由 CI 打包；darwin_aarch64 在本機用 `package.sh` 打包上傳，因為 GitHub 的 macOS runner 幾乎拿不到）
- 完成標準：乾淨的機器上 `elan toolchain install ccc-lean/lean4:…` 後 `lake add batteries && lake build` 成功。✓（elan 4.4.0、空的 `ELAN_HOME` 與快取；batteries 用索引裡的預建產物，不重編）

### P8 實戰驗證與可攜性（v0.8）✓

完成，見 [p8-mathlib.md](p8-mathlib.md)。

- 另外 clone 一份 mathlib，用 nlake 跑 update／build／cache get，量測並修 bug。
- `cache du`／`gc` 改用 Lean 實作，不依賴 `du`、`find`（Windows 可用）。

### P9 預建產物（v0.9）✓

完成，見 [p9-prebuilt.md](p9-prebuilt.md)。

- 索引條目記錄預建產物來源（依 Lean 版本與平台），`lake update` 後自動下載 `.olean`，沿用 Lake 的快取服務機制。
- 完成標準：依賴 batteries 的新專案第一次建置時不重編 batteries。

### P10 版本求解（v0.10）✓

完成，見 [p10-solve.md](p10-solve.md)。

- PubGrub 式回溯求解：找出同時滿足所有範圍的版本組合；無解時說明衝突來源。

Lean 固定在 v4.37.0：P11–P14 不跟進新版 Lean，改做 Mathlib 實測留下的問題。版本內容依實測調整（理由寫在各版文件）。

### P11 建置產物一進快取就去重（v0.11）✓

完成，見 [p11-relink.md](p11-relink.md)。

- Mathlib 的 `cache get`（`lake exe` 或 `lake update` 的 post-update hook 執行）解出的檔案若已在共用快取，立刻換成硬連結；restore 與收進快取時也一樣。
- 完成標準：Mathlib＋兩個專案跑完 update／cache get／build，不用 gc，總用量約 8–9 GB。

### P12 連結與 gc 的速度（v0.12）✓

完成，見 [p12-speed.md](p12-speed.md)。收進快取其實不慢（v0.8 的 955 秒是磁碟被搶），改處理連結與 gc。

- 只走訪 build 目錄、只看變過的目錄、直接算出快取路徑、平行處理。
- 結果：`lake cache gc` 127–176 s → 9 s；連結 6.4 萬個檔案約 100 s → 55 s（剩下的是 APFS `link()` 本身）。

### P13 索引補上更多預建產物（v0.13）✓

完成，見 [p13-builds.md](p13-builds.md)。

- 索引中 8 個套件都有 darwin_aarch64 預建產物（本機打包，`build-prebuilt.sh`）；`ccc-lean/index` 加了產生 linux 預建產物的 workflow（v0.14 發佈後執行）。
- 實測發現間接依賴（如 aesop 帶進的 batteries）拿不到預建產物：改成 Git 依賴只要指向索引中某版本的 commit 就使用它的預建產物。
- 結果：要求其中 7 個套件的新專案，第一次建置 8 個套件一個模組都不編譯。

### P14 使用文件與發佈（v0.14）✓

完成：使用說明 [README.md](../README.md)；發佈 `v4.37.0-lakeplus.2`。v0.14.1 修正發佈後發現的 Linux release 損壞與舊的 `libLake.a`，並改成只附 Lake 的發佈方式（`install-release.sh` 一行安裝），推了 tag `v4.37.0-lakeplus.3`。見 [p14-release.md](p14-release.md)。

- 使用者導向的 README（安裝、add／remove／publish、快取與 gc、離線、與官方 Lake 的差異）。
- 發佈 `v0.15.0`，再用它在 `ccc-lean/index` 執行 linux 預建產物的 workflow。

### P15 獨立為 nlake（v0.15）

- 從 ccc-lean/lean4 分出：只保留 Lake、LeanExport、測試、文件，歷史保留（第一個 commit 是 v4.37.0 的官方 Lake）。
- 改名 nlake：版本字串 `nlake 0.15.0 (Lake version …, Lean version …)`、工具鏈名稱 `nlake`、快取目錄 `~/.cache/nlake`（與官方 Lake 分開，`lake cache gc` 不會動到官方 Lake 的資料）。產物快取也改放這裡：官方 Lake 在 elan 底下會放在工具鏈目錄（`~/.elan/toolchains/<工具鏈>/lake/cache`），而安裝或升級 nlake 會重建工具鏈目錄，快取會跟著消失。指令與模組名稱仍是 `lake`／`Lake`（`lakefile.lean` 與 Lean server 需要）。
- 發佈留到最後處理（使用者指示）：tag 改為 `v0.15.0` 這種格式。

### 暫緩

- 跟進新版 Lean（多個 Lean 版本同時發佈）。
- Windows 實測、回饋上游。

## 與 ruolean 整合（選做，暫不排入）

- `lake exe` 可改用 ruolean 直接 JIT 執行 `.olean` 的 IR，跳過 C 編譯與連結（對應官方 RFC #5238）。

## 風險

- alternates 依賴鏡像存在：P1 內含偵測與重抓；P3 的 gc 不碰仍被引用的物件。
- 完整物件鏡像比單一 `--filter=tree:0` clone 大：只有一個專案時占用可能變多，多個專案共用後總量較小，且能離線。P1 的量測會一併比較。
- P6 依賴 rupm 網站的 API：索引離線時退回 manifest 已鎖定的 sha。
