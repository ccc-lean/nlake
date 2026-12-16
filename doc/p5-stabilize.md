# P5：穩固與發佈（v0.5）

## 做了什麼

### `lake cache gc` 加鎖

`gc` 會跨工作區刪東西，但 Lake 的建置沒有全域鎖：若 `gc` 跑到一半時另一個 Lake 正在建置或更新依賴，可能刪掉它剛要用的產物，或是 prune 掉新 clone 透過 alternates 用到的鏡像物件。

- 鎖檔：產物快取目錄的 `gc.lock`（沒有快取時用 git 鏡像目錄的）。
- `lake build` 等建置（`Workspace.runFetchM`、`runBuild`）、`lake update`、照 manifest 取得依賴（`materializeDeps`）都持有**共享**鎖，彼此不互相等待。
- `lake cache gc` 持有**排他**鎖：會等所有建置／更新結束，期間新開始的建置也會等它結束。需要等待時會印出訊息。
- 用的是作業系統的 `flock`（`IO.FS.Handle.lock`），行程結束（包括 Ctrl-C、當掉）時自動釋放，不會像鎖檔那樣卡住。上游 Lake 當初拿掉建置鎖檔就是因為卡住的問題。
- 快取目錄還不存在時不取鎖（不會為了鎖建立目錄；那時也沒有東西可以 gc）。
- 程式碼：`Lake/Util/Lock.lean` 的 `withFlock`、`Lake/Config/Env.lean` 的 `gcLockFile?`／`withGcShared`。
- 測試：`tests/lake/tests/cacheGc` 用另一個行程持有鎖，確認建置與 gc 會互相等待。

### CI

`.github/workflows/lake-plus.yml`：

- push 到 `lake-plus` 分支、PR、手動執行時，在 macOS（arm64）與 Linux（x86_64）上：安裝 elan 與官方 v4.37.0、用 `install.sh` 建置並安裝 lake-plus、跑完整 Lake 測試（`doc/ccc-claude/test-all.sh`），上傳每個測試的 log。
- fork 只建置 Lake，所以移除了上游的 20 個 workflow（完整 Lean 建置、自動關閉外部 PR、stale、jira 等），否則它們會在 fork 上失敗或做不該做的事。
- **還沒有實際跑過**：要 push 之後才會在 GitHub 上執行。Linux 的部分（尤其是 `install.sh` 重新連結 `libLake_shared.so`）只在 CI 上驗證，這台 Mac 上沒法跑。

### 發佈：elan 直接安裝

elan 支援 fork 來源（`[<origin>:]<version>`）。推一個像 `v4.37.0-lakeplus.5` 的 tag，CI 會在測試通過後打包並建立 GitHub release，之後任何人都可以：

```bash
elan toolchain install ccc-lean/lean4:v4.37.0-lakeplus.5
```

或在專案的 `lean-toolchain` 寫 `ccc-lean/lean4:v4.37.0-lakeplus.5`。

- `doc/ccc-claude/package.sh <tag>`：把安裝好的工具鏈打包成官方命名的 `lean-<版本>-<平台>.tar.zst` 與 `.zip`（一個頂層目錄）。本機試過：darwin_aarch64 的 `.tar.zst` 為 943 MB（zstd -3；CI 用 -19 會更小），解開後 `lake --version` 正常。
- elan 從 fork release 安裝這一步要等第一次發佈後才能驗證。

### 其他

- `doc/ccc-claude/test-all.sh`：跑全部 Lake 測試，`toolchain` 列為已知失敗（官方版同樣失敗），其他失敗時以非零結束並印出 log 尾端。
- `install.sh`：Linux 重新連結 `libLake_shared.so`；`NO_ELAN_LINK=1` 時不建立 elan 連結（CI 用）。

## 跟進上游 Lean

fork 的改動全在 `src/lake`、`tests/lake` 與 `doc/ccc-claude`，Lean 本體沒動，所以換到新版 Lean 時主要是 rebase Lake 的改動：

```bash
git fetch upstream tag v4.38.0 --no-tags --depth=1     # 新版的 tag
git switch -c lake-plus-4.38 lake-plus
git rebase --onto v4.38.0 v4.37.0                      # 把 v0.0 之後的 commit 搬到新版上
```

接著把基準版本改成新版：

- `doc/ccc-claude/install.sh` 的 `BASE_TOOLCHAIN`、`.github/workflows/lake-plus.yml` 的 `BASE_TOOLCHAIN`、`tests/lake/lean-toolchain`
- `elan toolchain install leanprover/lean4:v4.38.0`，然後 `install.sh`、`test-all.sh`

測試全過之後，推 `v4.38.0-lakeplus.N` tag 發佈。衝突大多會在上游也常改的檔案（`Lake/Load/Materialize.lean`、`Resolve.lean`、`CLI/Main.lean`）；新增的檔案（`GitMirror`、`CacheGc`、`Registry` 等）不會衝突。

## 驗證

- 本機完整 Lake 測試（安裝後的工具鏈）：見 v0.5 commit 訊息。
- 未驗證：CI 本身、Linux、elan 從 fork release 安裝。
