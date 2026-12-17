# P14：使用說明與發佈（v0.14、v0.14.1）

## v0.14

- 使用說明 [README.md](README.md)。
- 發佈 `v4.37.0-lakeplus.2`。

## 發佈後發現的問題（v0.14.1）

在索引 repo 的 GitHub workflow 上用 `lakeplus.2` 替套件產生 Linux 預建檔時，發現了兩個問題。本機與 CI 的測試都沒有測到。

### 1. Linux 的 release 裝起來是壞的

elan 在 Linux 上會優先下載 `.zip`。`package.sh` 用 `zip -y` 把符號連結原樣存進 zip，elan 解壓縮時卻把連結寫成一個內容只有目標檔名的小檔，`lib/libc++.so.1` 因此只剩幾個 byte。結果 clang 無法執行，凡是要編 C 的套件都失敗（`libc++.so.1: file too short`）。

- `lakeplus.1` 與 `lakeplus.2` 的 Linux zip 已從 release 刪除。只有 `.tar.zst` 時 elan 就用它，裝起來正常。
- `package.sh` 不再產生 zip。

macOS 的 release 原本就只有 `.tar.zst`，沒有這個問題。

### 2. 工具鏈的 `libLake.a` 還是官方的舊版

`import Lake` 的執行檔（例如 batteries 的 `runLinter`）會靜態連結工具鏈的 `libLake.a`。`install.sh` 換掉了 `lake`、Lake 的 `.olean` 與 `libLake_shared`，卻沒有換靜態函式庫，所以連結時找不到 lake-plus 新增的函式（`undefined symbol: l_Lake_Registry_register`）。macOS 的 batteries 預建檔沒有出錯，是因為 macOS 的連結預設允許未定義的符號，但那個 `runLinter` 執行時一樣會出問題。

- `install.sh` 替每個 Lake 模組產生 object 檔，自己打包 `libLake.a`。它和官方的一樣包含全部 Lake 模組；Lake 函式庫的 `static` facet 只含 `Lake.lean` import 到的模組。`libLeanExport.a` 也一併換掉。
- 新測試 `tests/linkLakePlus`：執行檔 `import Lake.Load.Registry` 並呼叫 lake-plus 才有的 `Lake.Registry.list`。用舊的 `libLake.a` 時連結失敗。

## 發佈方式改為只附 Lake

完整工具鏈約 730 MB，其中除了 Lake 都和官方 v4.37.0 相同，而 macOS 版要從本機上傳，要數十分鐘。依使用者的決定，之後的發佈：

- **`package-lake.sh`**：只打包與官方不同的檔案：`bin/lake`、Lake 的模組、`libLake.a`、`libLeanExport.a`、`libLake_shared`，並記下基準工具鏈。macOS 版約 45 MB。
- **`install-release.sh`**：一行安裝。它用 elan 安裝基準工具鏈，下載只含 Lake 的壓縮檔並組合，再以 `lean4-lakeplus` 登記到 elan：

  ```bash
  curl -sSfL https://raw.githubusercontent.com/ccc-lean/lean4/lake-plus/doc/ccc-claude/install-release.sh | bash
  ```

- macOS 的 `lake` 改成和官方一樣動態連結 `libLake_shared`：35 KB，原本是 200 MB 的靜態執行檔。Linux 的 `lake` 仍是靜態的：`leanc` 連結執行檔時會加入靜態的 Lean 函式庫，而 Linux 上無法在本機驗證另一種連結方式。
- CI 打 tag 時兩種都產生：Linux 的完整工具鏈給 `elan toolchain install` 用（索引的 workflow 需要），再加上只含 Lake 的壓縮檔，並檢查它能用 `install-release.sh` 安裝。macOS 只上傳只含 Lake 的壓縮檔。

代價：`lean-toolchain` 不能寫 `ccc-lean/lean4:…` 讓 elan 在 macOS 上自動安裝，要用 `elan override set lean4-lakeplus`。

## 結果

- `v4.37.0-lakeplus.3`：修正以上問題。
- 索引中除 mathlib 外的 8 個套件都有 macOS 預建檔；Linux 預建檔由索引 repo 的 workflow 產生。

## 加快發佈與測試（v0.14.2）

v0.14 的發佈大多花在等待：分支 CI 通過才打 tag，tag 的 CI 又把同一個 commit 重測一次，之後從本機上傳 730 MB。v0.14.2 的改動：

- **`release.sh <tag>`**：一個指令做完發佈。它依序確認 HEAD 已推送且 CI 通過、本機安裝並打包 macOS 只含 Lake 的壓縮檔、打 tag、等 release 建好、上傳（約 45 MB），最後用 `install-release.sh` 實際安裝一次檢查。
- **tag 不重測**：分支上同一個 commit 的 CI 已通過時，tag 的 CI 只打包與發佈，省約 10 分鐘。
- **測試平行執行**：`JOBS=3 test-all.sh`。本機整套從 9–10 分鐘降到 3 分鐘（105 通過），CI 也用 3 個。每個測試原本就有自己的狀態目錄（`run_test.sh`），所以可以同時跑。
