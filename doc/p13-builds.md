# P13：索引補上更多預建產物（v0.13）

## 結果

預設索引 [`ccc-lean/index`](https://github.com/ccc-lean/index) 裡 Mathlib 以外的 8 個套件（v4.37.0 那一組）現在都有 macOS（darwin_aarch64）的預建檔：

| 套件 | 版本 | 壓縮檔 | 平台 |
|---|---|---|---|
| batteries | 4.37.0 | 39 MB | darwin_aarch64 |
| aesop | 4.37.0 | 31 MB | any（套件宣告 `platformIndependent`） |
| Qq | 4.37.0 | 4.8 MB | darwin_aarch64 |
| plausible | 4.37.0 | 3.1 MB | darwin_aarch64 |
| LeanSearchClient | 4.37.0 | 1.1 MB | darwin_aarch64 |
| Cli | 4.37.0 | 1.6 MB | darwin_aarch64 |
| importGraph | 4.37.0 | 120 MB（含可執行檔） | darwin_aarch64 |
| proofwidgets | 0.0.123 | 11 MB（含 widget JS） | darwin_aarch64 |

一個新專案依版本要求其中 7 個（`aesop`、`Qq`、`plausible`、`proofwidgets`、`LeanSearchClient`、`importGraph`、`Cli`），在乾淨的快取下：`lake update` 28 秒，第一次 `lake build` 下載約 230 MB 後完成，**8 個套件（含間接依賴的 batteries）一個模組都沒有編譯**，只編了專案自己的 `App`。

Mathlib 本身不做：它有自己的快取（`lake exe cache get`），而且 v0.11 起已與 Lake 的共用快取整合。

## 實測中發現並修正的問題

### 1. 間接依賴拿不到預建檔

第一次實測時 batteries 還是編了 27 個模組。原因是它不是專案直接要求的：aesop 的 lakefile 以 Reservoir scope＋`rev` 要求 batteries，而 `lake update` 會沿用 aesop 自己 `lake-manifest.json` 裡鎖定的項目。只有「從索引解析」的依賴會記錄 `buildUrl`。

**修正**：Git 依賴（不論是直接寫 `git`、經 Reservoir，或是沿用依賴的 manifest）只要指向索引中某版本的**同一個 repository、同一個 commit**，就使用那個版本的預建檔。查詢只在 `lake update` 時進行，`lake build` 不會連網；索引每次執行最多抓一次，只在 verbose 時顯示，抓不到時沿用先前的副本或直接跳過，不會讓 update 失敗。

這對 Mathlib 生態系特別重要：這些套件彼此都是用 Git 互相要求的。

### 2. `lake publish --build` 拒絕版本不符的套件

plausible 的 lakefile 寫 `version = "0.1.0"`，tag 與索引都是 4.37.0。`lake publish` 一律要求兩者相同，所以無法替它加預建檔。現在只有「新增版本」時檢查；替索引中已有的版本（同一個 commit）加預建檔時不檢查。

### 3. 索引檔案的格式

`lake publish` 原本用 Lean 的 `Json.pretty` 寫檔，每次都把整個檔案改成另一種排版，diff 很難看。改成兩格縮排、每項一行、key 排序（與 `jq -S` 相同），索引裡所有檔案也一併轉成這個格式。

## 工具

- `doc/ccc-claude/build-prebuilt.sh [--publish] <index checkout> <package> [workdir]`：取出套件在索引中的最新版本、在該 tag clone、用 lake-plus 建置（快取獨立）、`lake pack`；`--publish` 另外上傳到索引 repo 的 release `builds`，並用 `lake publish --build` 記錄。
- 索引 repo 的 `.github/workflows/builds.yml`：在 GitHub 的 Linux runner 上用同一個腳本產生 linux 預建檔，並把記錄 commit 回索引（手動觸發）。它安裝 lake-plus release，需要包含上面第 2 點修正的版本，所以在 v0.14 發佈 `v4.37.0-lakeplus.2` 後執行。

## 測試

`tests/index` 新增：

- 經 Git 要求、指向索引版本 commit 的依賴使用預建檔，不編譯；
- 依賴的 manifest 裡鎖定的項目（app → hub → baz）也一樣；
- 替已有版本加預建檔時，不檢查 lakefile 的版本，新增版本時仍檢查；
- 索引檔案的格式。
