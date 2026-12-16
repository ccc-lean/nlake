# P6：rupm 索引與 semver 依賴（v0.6）

## 目標

像 cargo 那樣寫依賴：寫名稱和版本範圍，由工具挑出合適的版本並鎖定。不需要中央伺服器或儲存空間：索引只是一個 git repo，每個套件一個 JSON 檔，記錄每個版本的 tag、commit 與 toolchain；原始碼仍留在作者自己的 repo。格式見 [index-format.md](index-format.md)，由 rupm 的 `rupm publish` 寫入。

## 使用方式

```toml
[[require]]
name = "batteries"
version = "^4.37"
```

```lean
require batteries @ "^4.37"
```

沒有 `git`／`path` 來源、也沒有 scope 的依賴，從索引解析（預設 `https://github.com/ccc-lean/index`，`LAKE_INDEX_URL` 可改，設成空字串則停用）。`require "owner" / "name"` 這種有 scope 的寫法照舊查 Reservoir。

### 新指令

```bash
lake add batteries               # 加上 version = "^<最新版>" 並解析（像 cargo add）
lake add batteries@~4.37         # 指定範圍
lake add mylib --git <url> --rev main
lake outdated                    # 鎖定版本、範圍內最新、整體最新
lake tree                        # 依賴樹，含鎖定的版本或 commit
```

`lake outdated` 的輸出：

```
package  locked  in range  newest
foo      1.0.0   1.0.0     2.0.0
```

`lake tree` 的輸出（`(*)` 表示前面已列過；`wants` 表示這個套件要求的範圍不包含實際使用的版本）：

```
h
├── foo v2.0.0
└── bar v0.1.0
    └── foo v2.0.0 (wants ^1.0) (*)
```

## 解析規則

1. 取得索引：用 git 抓到 Lake 的快取目錄（`LAKE_INDEX_DIR`，預設 `~/.cache/lake/index`），60 秒內抓過就不重抓；`--offline` 時用上次抓到的。
2. 在符合範圍、未撤回（yanked）的版本中，選 `toolchain` 的 Lean 版本與目前 Lean 相同的最新版；沒有的話選範圍內最新版並警告。沒寫範圍時只考慮正式版（不含預發佈）。
3. 照索引記錄的 `repo` 與 `rev`（完整 sha）取得原始碼，經過 P1 的 git 鏡像，所以跨專案共用、能離線。鎖定的是 sha 而不是 tag：tag 之後被改指向也不會影響。checkout 後確認 HEAD 就是該 sha。
4. `lake-manifest.json` 的該筆依賴多記 `version` 與 `index`。之後的建置直接用鎖定的 sha，不再查索引。
5. lakefile 的範圍改了而鎖定版本不在新範圍內時，建置會警告「manifest out of date: version range」，提示執行 `lake update`；`lake update` 只在範圍內升級。
6. 依賴的依賴也一樣從索引解析。Lake 每個套件只用一個版本（先解析到的，通常是根套件的那個）；某個套件要求的範圍不包含實際使用的版本時，`lake update` 會警告，`lake tree` 也會標出 `wants`。

## 程式碼

- `src/lake/Lake/Load/Index.lean`（新）：索引的 JSON 格式、取得與讀取（`git show`）、版本選擇。
- `src/lake/Lake/Load/Materialize.lean`：沒有來源與 scope 的依賴改從索引解析（原本直接報錯）。
- `src/lake/Lake/Load/Manifest.lean`：`PackageEntry` 的 `version?`、`index?`。
- `src/lake/Lake/Load/Resolve.lean`：範圍變更的 manifest 檢查、版本衝突警告。
- `src/lake/Lake/Config/Env.lean`：`LAKE_INDEX_URL`、`LAKE_INDEX_DIR`。
- `src/lake/Lake/CLI/Deps.lean`（新）、`Main.lean`、`Help.lean`：`lake add`、`lake outdated`、`lake tree`、`--git`。
- 版本範圍語法沿用 Lake 原有的 `VerRange`（`^`、`~`、比較子、`||`、萬用字元）。

## 測試

`tests/lake/tests/index`（全部用本機 git repo，不連網）：

- 範圍內選最新、跳過撤回的版本、優先選相同 Lean 版本、沒有相容版本時警告、沒寫範圍、範圍內沒有版本、索引中沒有該套件
- manifest 記錄 `version`／`index`／`rev`，HEAD 與索引的 sha 相符；改範圍後的警告與 `lake update`
- 依賴的依賴、Lean 設定檔（`require foo @ "~1.0"`）、離線用已抓過的索引、tag 被改指向時仍用索引的 sha
- `lake add`（TOML／Lean、有無範圍、Git 來源、重複加入）、`lake outdated`、`lake tree`（含衝突標示）、版本衝突警告

測試環境預設 `LAKE_INDEX_URL=`（停用），不會連到預設索引。

## 量測

本機建一個索引（`file://`），收錄 GitHub 上的 batteries、aesop、Qq 的 v4.37.0（真實 commit）。比較兩個專案 P、Q 用 `git` + `rev` 與用 `version = "^4.37"` 寫同樣三個依賴（皆為 lake-plus，各用全新的鏡像目錄；冷啟動受網路影響，git 方式跑了兩次）：

| | `git` + `rev` | 索引 `version = "^4.37"` |
|---|---:|---:|
| P `lake update`（冷，鏡像空的） | 38.6 s／27.8 s | 20.5 s |
| Q `lake update`（鏡像已有） | 3.1 s／2.9 s | 1.8 s |
| Q 刪掉 `.lake` 後 `--offline resolve-deps` | — | 0.4 s |
| Q `--offline update`（用已抓的索引） | — | 0.3 s |
| `lake outdated`／`lake tree`／`lake add batteries` | — | 0.3 s／0.2 s／0.3 s |

冷啟動的時間主要是網路抓取，兩種寫法差不多（差異在網路波動範圍內）。索引方式少了「把 tag 解析成 commit」這一步（索引已記錄 sha，直接抓該 commit），第二個專案略快。查索引本身的成本很小（索引 repo 本機已有時不到 0.1 s）。

`lake tree` 的實際輸出：

```
Q
├── batteries v4.37.0
├── aesop v4.37.0
│   └── batteries v4.37.0 (*)
└── Qq v4.37.0
```

（aesop 自己用 `git` 依賴 batteries；因為名稱相同，用的是 Q 從索引解析到的那一份。）

## 尚未做

- **rupm 端**：`rupm publish` 寫入索引、`ccc-lean/index` repo 本身。在那之前，預設索引不存在，要用 `LAKE_INDEX_URL` 指向自己的索引 repo。
- **版本求解**：每個套件只用一個版本，由先解析到的決定，不做 cargo 那樣的回溯求解；衝突時只警告。
- **預建產物**：路線圖中「從該版本的 GitHub Release 下載預建產物」沿用 Lake 既有的 release 機制（套件自己設定 `releaseRepo`），沒有另外整合進索引。
