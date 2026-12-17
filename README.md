# nlake

nlake 是 Lean 4 的建置工具 Lake 的改良版，以 Lean v4.37.0 為基礎；原名 lake-plus，原本是 [ccc-lean/lean4](https://github.com/ccc-lean/lean4) 的 `lake-plus` 分支。它和 Lean 分開發佈：安裝時使用 elan 裝的官方 Lean，只把其中的 Lake 換成 nlake。

nlake 與官方 Lake 相容：同樣的 `lakefile.lean`／`lakefile.toml`、同樣的 `lake-manifest.json`，官方 Lake 的專案不用改就能用。不同的是：

- **依賴寫版本範圍**（像 cargo）：`version = "^4.37"`，由套件索引挑出合適的版本並一起求解。
- **常用套件有預建檔**：batteries、aesop、Qq、ProofWidgets 等第一次建置時直接下載，不用重編。
- **建置產物跨專案共用**：同一份產物在硬碟上只存一份。Mathlib＋兩個專案約 9 GB，官方 Lake 是 23 GB。
- **git 只 clone 一次**：所有專案共用一份鏡像，`--offline` 可完全離線。
- **`lake update` 失敗會整個復原**，不會留下一半更新的依賴。
- 新指令：`lake add`、`lake remove`、`lake outdated`、`lake tree`、`lake publish`、`lake cache du`、`lake cache gc`。

各版本的設計與量測在 [doc/roadmap.md](doc/roadmap.md) 與 `doc/p*.md`。

## 安裝

需要 [elan](https://github.com/leanprover/elan)。一行安裝最新的 release：

```bash
curl -sSfL https://raw.githubusercontent.com/ccc-lean/nlake/main/scripts/install-release.sh | bash
```

它會用 elan 安裝官方的 `leanprover/lean4:v4.37.0`（若還沒有），下載 release 裡只含 Lake 的壓縮檔（macOS 約 45 MB），組合成 `~/.local/share/nlake`，並以 `nlake` 的名稱登記到 elan。指定版本：`… | bash -s -- v0.15.0`。

在專案裡使用（只影響這台電腦，`lean-toolchain` 不變，其他人仍用官方工具鏈）：

```bash
elan override set nlake
```

Lean 本身就是官方 v4.37.0，`.olean` 可以互通，依賴套件的 `lean-toolchain` 寫 `leanprover/lean4:v4.37.0` 也沒問題。Release 提供 macOS（Apple silicon）與 Linux（x86_64）。

Linux 另有完整的工具鏈，可以直接用 elan 安裝，`lean-toolchain` 也能寫它（CI 用）：

```bash
elan toolchain install ccc-lean/nlake:v0.15.0
```

從原始碼安裝：

```bash
git clone https://github.com/ccc-lean/nlake && cd nlake && scripts/install.sh
```

它用 elan 的官方 v4.37.0 建好 Lake，再組合成同樣的 `nlake` 工具鏈，在 Apple silicon 上約需幾分鐘。

指令仍叫 `lake`：`lakefile.lean` 都寫 `import Lake`，Lean server 也呼叫 `lake serve`，所以 nlake 必須以工具鏈裡的 `lake` 出現。`lake --version` 會顯示 `nlake 0.15.0 (…)`。elan 依專案選工具鏈，所以沒有設定 `nlake` 的專案照樣用官方 Lake，兩者不會衝突。

## 依賴

### 從索引加入

```bash
lake add batteries               # 加上 version = "^4.37.0"，解析並下載
lake add aesop@~4.37             # 指定範圍
lake add mylib --git https://github.com/me/mylib --rev main
lake remove batteries            # 或 lake rm
```

`lakefile.toml` 裡的寫法：

```toml
[[require]]
name = "batteries"
version = "^4.37"
```

`lakefile.lean`：

```lean
require batteries @ "^4.37"
```

沒有 `git`／`path` 來源、也沒有 scope 的依賴從套件索引解析。預設索引是 [`ccc-lean/index`](https://github.com/ccc-lean/index)，目前收錄 Mathlib v4.37.0 用到的套件：mathlib、batteries、aesop、Qq、plausible、proofwidgets、LeanSearchClient、importGraph、Cli。`require "owner" / "name"` 這種有 scope 的寫法照舊查 Reservoir；寫了 `git` 的依賴照舊用 git。

範圍的寫法與 cargo 相同：`^1.2`（與 1.2 相容）、`~1.2`（1.2.x）、`>=1.0, <2.0`、`*`。

### 查看

```bash
lake outdated     # 每個依賴：鎖定的版本、範圍內最新、整體最新
lake tree         # 依賴樹，含鎖定的版本或 commit
```

### 更新

```bash
lake update            # 所有依賴一起重新求解
lake update aesop      # 只更新 aesop，其他維持鎖定的版本
```

所有來自索引的套件一起求解：每個套件只用一個版本，所有範圍必須同時成立，必要時退回較舊的版本；無解時說明是哪些需求衝突，不改任何東西。

`lake update` 是交易式的：任何一步失敗（網路斷、rev 不存在、設定錯誤）都會把依賴、manifest 與 `lean-toolchain` 還原到開始前的狀態。

### 預建檔

索引可以替某個版本列出預建檔，也就是在某個 Lean 版本與平台上建好的 `.lake/build`。`lake update` 會把符合的那一份記進 manifest（`buildUrl`），`lake build` 先下載解開，失敗才從原始碼建置。

以 git 要求的依賴也一樣：只要它指向索引中某版本的同一個 repository、同一個 commit 就會用到。這包括依賴自己的 manifest 帶進來的套件，例如 aesop 帶進來的 batteries。

目前預設索引中除了 mathlib，每個套件都有 macOS（Apple silicon）的預建檔。Linux 的預建檔由索引 repo 的 GitHub workflow 產生。Mathlib 本身用它自己的快取：`lake exe cache get`。

## 快取與空間

### 共用產物快取

官方 Lake 的產物快取預設只讀不寫，nlake 預設寫入。相同工具鏈、相同原始碼、相同選項的建置產物在所有專案之間共用；各專案 `.lake/build` 裡的檔案是快取的硬連結，不多佔空間，內容與官方 Lake 相同。

快取位置是 `~/.cache/nlake`（或 `$XDG_CACHE_HOME/nlake`），可以用 `LAKE_CACHE_DIR` 改。Mathlib 的 `cache get` 解出來的檔案，在 `lake exe cache get` 或 `lake update` 結束時換成快取的硬連結，所以第二個用 Mathlib 的專案幾乎不佔額外空間。

| 設定 | 效果 |
|---|---|
| （預設） | 讀取並寫入共用快取 |
| `LAKE_ARTIFACT_CACHE=read` | 只讀不寫（官方 Lake 的預設，適合只消費快取的 CI） |
| `LAKE_ARTIFACT_CACHE=false`，或套件設定 `enableArtifactCache = false` | 不用快取 |

### 看用量、清理

```bash
lake cache du                         # 快取、git 鏡像、每個用過的專案 .lake 各佔多少
lake cache gc --dry-run               # 列出會刪掉什麼
lake cache gc                         # 刪掉沒有任何專案在用的產物
lake cache gc --older-than=30         # 只刪 30 天沒用過的
```

nlake 會記得用過哪些專案（`~/.cache/nlake/workspaces`），gc 只刪除所有現存專案都不再引用的產物。專案目錄被刪掉之後，它的產物在下一次 gc 時一起清掉。gc 會先等進行中的建置結束；同樣地，gc 執行期間開始的建置也會等它結束。

## git 鏡像與離線

每個 git 依賴只 clone 一次，放在 `~/.cache/nlake/git`，各專案的 `.lake/packages/<名稱>` 從鏡像建立。

```bash
lake --offline update      # 或 LAKE_OFFLINE=1：只用鏡像與已抓過的索引，不連網
lake --offline build
```

| 環境變數 | 用途 |
|---|---|
| `LAKE_INDEX_URL` | 套件索引的 git URL；設成空字串則停用索引 |
| `LAKE_INDEX_DIR` | 索引的本機副本放哪裡 |
| `LAKE_GIT_MIRROR_DIR` | git 鏡像目錄；設成空字串則關閉 |
| `LAKE_GIT_MIRROR=0` | 關閉鏡像，回到每個專案各自 clone |
| `LAKE_OFFLINE=1` | 等同 `--offline` |
| `LAKE_CACHE_DIR` | 產物快取目錄 |
| `LAKE_ARTIFACT_CACHE` | `true`（預設）、`read`、`false` |
| `LAKE_REGISTRY_DIR` | 專案登記目錄（`cache du`／`gc` 用）；設成空字串則關閉 |

## 發佈自己的套件

索引只是一個 git repo，每個套件一個 JSON 檔，格式見 [index-format.md](doc/index-format.md)。原始碼留在套件自己的 repo。

```bash
git tag v0.2.0 && git push origin v0.2.0
lake publish                          # 檢查後印出索引條目
lake publish --index ../index         # 寫進索引 checkout 的 packages/<名稱>.json
```

然後在索引 repo commit 並開 PR。`lake publish` 會檢查：

- 工作樹沒有未 commit 的改動；
- tag 指向 HEAD，且已推到 `origin`；
- 套件設定的 `version` 與 tag 相同；
- 版本沒有發佈過（版本不可變）；
- 名稱沒有被別的 repo 用掉。

依賴範圍會一起記錄，供求解使用。

加上預建檔：

```bash
lake build && lake pack mylib-0.2.0-linux.tar.gz
# 上傳到任何可以下載的位置，例如 GitHub release（lake upload <tag>）
lake publish --index ../index --build https://…/mylib-0.2.0-linux.tar.gz
```

已發佈的版本可以事後追加預建檔，但同一個 Lean 版本與平台只能有一份。`scripts/build-prebuilt.sh` 會替索引中的套件自動做以上全部步驟。

## 與官方 Lake 的差異

| | 官方 Lake v4.37.0 | nlake |
|---|---|---|
| 依賴 | git URL＋rev，或 Reservoir | 另可寫版本範圍，從索引一起求解 |
| 預建檔 | 套件自己設定的 GitHub release | 另有索引列出的預建檔，間接依賴也適用 |
| 產物快取 | 預設不寫入 | 預設寫入，跨專案共用硬連結 |
| Mathlib `cache get` | 每個專案一份 | 換成快取的硬連結 |
| git | 每個專案各自 clone | 共用鏡像，可離線 |
| `lake update` 失敗 | 可能留下一半更新的依賴 | 全部復原；有鎖，不會同時執行兩個 |
| 清理 | `lake clean`（單一專案） | `lake cache du`、`lake cache gc`（全部專案） |
| 環境變數 | 不在 trace 裡，改了不會重建 | `trackEnv = ["VAR"]` 列出的變數改了就重建 |

不相容之處：

- 共用快取預設寫入，所以 `~/.cache/nlake` 會成長，需要時用 `lake cache gc` 清理。要和官方行為一樣，設 `LAKE_ARTIFACT_CACHE=read`。
- `lake-manifest.json` 多了選填欄位（`version`、`index`、`buildUrl`），官方 Lake 讀得懂這個檔案，只是會忽略這些欄位。
- 只支援 Lean v4.37.0，尚未在 Windows 上測試。
