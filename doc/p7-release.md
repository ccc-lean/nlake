# P7：第一次發佈（v0.7）

## 做了什麼

### CI 跑通

第一次在 GitHub 上執行時發現並修正（v0.6.1）：

- `install.sh` 把 elan 的工具鏈名稱（`leanprover/lean4:v4.37.0`）當成目錄名稱，Linux 上找不到工具鏈。現在兩種寫法都接受。
- GitHub 已不支援 `macos-14` runner，改用 `macos-latest`；actions 升到 Node 24 的版本。
- Linux 重新連結 `libLake_shared.so` 改用 `leanc -shared`（與 Lake 連結共享函式庫的方式相同），在 CI 上第一次就成功。

### 修正：建置產物也放進 `.lake/build`

CI 在 Linux 上跑 `lake comparator` 測試時發現：lake-plus 預設啟用共用產物快取（v0.3），而 Lake 預設不把快取中的產物還原到建置目錄，於是 `.lake/build/lib/lean` 裡沒有 `.olean`。Lake 自己會把產物路徑直接傳給 `lean`，所以平常建置正常；但依 `LEAN_PATH` 找 `.lake/build` 的工具（直接執行 `lean`、`lake env lean`、匯出工具、comparator）會找不到模組。

`restoreAllArtifacts` 的預設改為 `true`：產物以硬連結放進建置目錄，不多佔空間，`.lake/build` 的內容與官方 Lake 相同。`tests/cacheGc` 加上檢查；`tests/cache`、`tests/cacheAtomicWrite` 測的是不還原的模式，明確設 `LAKE_RESTORE_ARTIFACTS=false`。

### 預設索引上線

建立了 [`ccc-lean/index`](https://github.com/ccc-lean/index)，放入 Mathlib v4.37.0 所用的套件與 Mathlib 本身：batteries、aesop、Qq、plausible、proofwidgets（0.0.123）、LeanSearchClient、importGraph、Cli、mathlib，皆為該 release 實際鎖定的 commit。條目由 `doc/ccc-claude/seed-index.sh` 產生：輸入「名稱 URL commit」，找出指向該 commit 的版本 tag，從 GitHub 讀取該 commit 的 `lean-toolchain`。

用預設索引從頭驗證過（未設 `LAKE_INDEX_URL`）：

```bash
lake add batteries     # lakefile.toml 加上 version = "^4.37.0"
lake build             # 抓 batteries v4.37.0（18769424）並建置
```

### `lake publish`

發佈一個版本的檢查與索引條目產生；不上傳任何東西，原始碼留在套件自己的 repo：

```bash
git tag v0.2.0 && git push origin v0.2.0
lake publish                          # 檢查後印出索引條目 JSON
lake publish --index ../index         # 寫入索引 checkout 的 packages/<name>.json
```

檢查項目：工作樹沒有未 commit 的改動；tag（預設為 HEAD 上的版本 tag）指向 HEAD；tag 已推到 `origin` 且指向同一個 commit；套件設定有 `version` 時須與 tag 一致。寫入索引時：已發佈的版本拒絕覆寫（版本不可變），套件已由別的 repo 發佈時拒絕（名稱先到先得）。條目包含版本、tag、commit、toolchain，以及依賴（名稱＋範圍或 git 來源）。

`rupm publish` 可以直接呼叫 `lake publish --index` 再 commit／push 索引，或照 [index-format.md](index-format.md) 自行實作。

### `lake remove`

```bash
lake remove batteries      # 或 lake rm
```

從 `lakefile.toml` 刪掉該 `[[require]]` 表格，或從 `lakefile.lean` 刪掉 `require` 那一行（含縮排的續行），然後更新 manifest。

## 程式碼

- `src/lake/Lake/CLI/Deps.lean`：`publish`、`remove`。
- `src/lake/Lake/CLI/Main.lean`、`Help.lean`：`lake publish`（`--tag`、`--index`）、`lake remove`／`lake rm`。
- `doc/ccc-claude/seed-index.sh`：由已知 release 產生索引條目。
- 測試：`tests/lake/tests/index` 加上 `remove`（TOML／Lean）與 `publish`（沒有 tag、版本不符、tag 未推送、工作樹有改動、印出條目、寫入索引、重複發佈、寫入後可被解析）。

## 發佈

tag `v4.37.0-lakeplus.1` 觸發 CI 的 release job，產生 macOS（arm64）與 Linux（x86_64）的 elan 壓縮檔。
