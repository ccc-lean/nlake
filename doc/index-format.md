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
| `versions[].deps` | | 該版本的依賴（名稱與版本範圍），僅供顯示與工具使用；Lake 實際依據套件自己的 lakefile |
| `versions[].yanked` | | 撤回：`true` 的版本不會被新的解析選中，但已鎖定它的專案照樣能用 |
| `versions[].published` | | 發佈時間（ISO 8601） |

規則：

- 只增不刪。版本不能修改（同一個 `version` 的 `rev` 不能變）；要撤回就設 `yanked`。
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

1. 取得（或更新）索引 repo。60 秒內抓過就不再抓；離線（`--offline`）時用上次抓到的內容。
2. 在 `packages/<name>.json` 中找出未撤回、符合範圍的版本。
3. 優先選 `toolchain` 的 Lean 版本與目前 Lean 相同的最新版；沒有的話選範圍內最新的一版並警告。
4. 照 `repo` 與 `rev` 取得原始碼（經過 git 鏡像）。checkout 後確認 HEAD 就是 `rev`。
5. 在 `lake-manifest.json` 中記下 `version` 與 `index`，之後的建置直接用鎖定的 sha，不再查索引。

版本範圍語法沿用 Lake 的：`^1.2`、`~1.2.3`、`>=1.0, <2.0`、`=1.2.3`、`1.x`、`*`，可用 `||` 連接。
