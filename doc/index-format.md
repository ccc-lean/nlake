# rupm Lean 套件索引格式（第 1 版）

lake-plus（v0.6 起）從這個索引解析 `version = "^1.2"` 這種依賴；rupm 的 `rupm publish` 負責寫入。索引只記錄「哪個名稱的哪個版本在哪個 repo 的哪個 commit」，不存放任何原始碼或建置產物。

## 索引是一個 git repo

預設是 `https://github.com/ccc-lean/index`，可用環境變數 `LAKE_INDEX_URL` 改成別的 git URL（包括本機的 `file://` 路徑）；設成空字串則停用索引。

```
config.json              {"schemaVersion": 1}
packages/<name>.json     每個套件一個檔案
```

- `<name>` 是套件在 lakefile 裡宣告的名稱（`name = "..."`），大小寫照原樣。檔名中不能有 `/`；名稱中若有 `.`、`-` 等字元照寫。
- 名稱先到先得：第一個發佈某名稱的 repo 擁有它，之後只接受同一個 `repo` 的新版本（由 rupm 檢查）。

## `packages/<name>.json`

```json
{
  "name": "batteries",
  "repo": "https://github.com/leanprover-community/batteries",
  "description": "The \"batteries included\" extended library for Lean 4",
  "versions": [
    {
      "version": "4.37.0",
      "tag": "v4.37.0",
      "rev": "1c2bd5f0a5e8f4c8e1e1a9d7a0c0f0b6e4b0d1a2",
      "toolchain": "leanprover/lean4:v4.37.0",
      "subDir": null,
      "deps": [{"name": "foo", "version": "^1.2"}],
      "yanked": false,
      "builds": [
        {"toolchain": "leanprover/lean4:v4.37.0", "platform": "darwin_aarch64",
         "url": "https://github.com/o/r/releases/download/v4.37.0/batteries-darwin_aarch64.tar.gz"}
      ],
      "published": "2026-12-16T08:00:00Z"
    }
  ]
}
```

| 欄位 | 必要 | 說明 |
|---|---|---|
| `name` | ✓ | 與檔名相同 |
| `repo` | ✓ | git URL（Lake 用它 clone，會經過 git 鏡像與 `LAKE_PKG_URL_MAP`） |
| `description` | | 一行說明 |
| `versions[].version` | ✓ | semver：`主.次.修`，可有 `-預發佈` 後綴（不可有 `v` 前綴） |
| `versions[].tag` | ✓ | 該版本的 git tag |
| `versions[].rev` | ✓ | tag 發佈時指向的完整 commit sha（40 字元）。Lake 鎖定的是這個 sha，不是 tag；tag 之後被改指向也不受影響 |
| `versions[].toolchain` | ✓ | 該 commit 的 `lean-toolchain` 內容 |
| `versions[].subDir` | | 套件在 repo 中的子目錄 |
| `versions[].deps` | | 該版本的依賴：`{"name", "version"}` 是索引中的套件與版本範圍（省略 `version` 表示任一正式版），Lake 解版本時使用；`{"name", "git"}`、`{"name", "path": true}` 只供顯示。應與套件自己的 lakefile 一致（`lake publish` 自動產生） |
| `versions[].yanked` | | 撤回：`true` 的版本不會被新的解析選中，但已鎖定它的專案照樣能用 |
| `versions[].published` | | 發佈時間（ISO 8601） |
| `versions[].builds` | | 預建產物（選填欄位，不認得它的工具忽略即可） |
| `builds[].toolchain` | ✓ | 建置所用的工具鏈；Lake 比對其 Lean 版本 |
| `builds[].platform` | | `darwin_aarch64`、`darwin`、`linux`、`linux_aarch64`、`windows`（與 Lean release／elan 相同的名稱），或 `any`（`platformIndependent` 的套件）；預設 `any` |
| `builds[].url` | ✓ | `lake pack` 產生的建置壓縮檔（`.lake/build` 的內容）的 URL |

規則：

- 只增不刪。版本不能修改（同一個 `version` 的 `rev` 不能變）；要撤回就設 `yanked`。
- 例外：`builds` 可以事後追加（原始碼不變，只是多了某個 Lean 版本／平台的預建產物）。
- `versions` 的順序不重要，Lake 依 semver 比較。

## Lake 怎麼用

```toml
[[require]]
name = "batteries"
version = "^4.37"
```

```lean
require batteries @ "^4.37"
```

（沒有 `git`／`path` 來源、也沒有 scope 時才查索引；`require "owner" / "name"` 這種有 scope 的寫法照舊查 Reservoir。）

`lake update` 時：

1. 取得（或更新）索引 repo，每次執行 Lake 抓一次；離線（`--offline`）時用上次抓到的內容。
2. 解版本：從根套件的需求出發，沿著選中版本的 `deps` 一起解，讓所有範圍同時成立（每個套件只用一個版本）。候選版本為未撤回、符合範圍者，優先 `toolchain` 的 Lean 版本與目前 Lean 相同者，再依新到舊；某個選擇使後面的需求無解時退回改選較舊的版本。完全無解時說明衝突（誰要求了哪個範圍、索引裡有哪些版本），不改動任何東西。部分更新（`lake update foo`）時，其他已鎖定的版本視為固定。
3. 選中的版本若不是給目前 Lean 建的，警告。
4. 照 `repo` 與 `rev` 取得原始碼（經過 git 鏡像）。checkout 後確認 HEAD 就是 `rev`。
5. 在 `lake-manifest.json` 中記下 `version` 與 `index`，之後的建置直接用鎖定的 sha，不再查索引。若該版本有符合目前 Lean 版本與平台的 `builds`，也記下 `buildUrl`。
   以 Git 要求（直接寫 `git`、經 Reservoir，或沿用某個依賴的 `lake-manifest.json`）的依賴，若指向索引中某版本的同一個 repository、同一個 commit，也記下那個版本的 `buildUrl`（lake-plus v0.13）。
6. 建置時，有 `buildUrl` 的依賴先下載並解開預建產物到它的 `.lake/build`（與 GitHub release 的建置相同機制），失敗才從原始碼建置。

版本範圍語法沿用 Lake 的：`^1.2`、`~1.2.3`、`>=1.0, <2.0`、`=1.2.3`、`1.x`、`*`，可用 `||` 連接。
