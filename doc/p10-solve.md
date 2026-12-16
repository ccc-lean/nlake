# P10：版本求解（v0.10）

## 做了什麼

之前每個依賴各自挑版本：先遇到誰就照誰的範圍選最新版，後面的套件若要求不同範圍只會警告。現在 `lake update` 先把所有來自索引的套件一起解：

- 從根套件的需求出發，沿著選中版本在索引中列出的 `deps`（`lake publish` 自動記錄）一路展開。
- 每個套件只用一個版本，所有範圍必須同時成立。
- 依需求出現的順序逐一決定；候選版本為未撤回、符合目前已知所有範圍者，先試給目前 Lean 建的，再由新到舊。
- 某個選擇讓後面的需求無解時，退回上一個選擇改試下一個版本（回溯）。
- 完全無解時中止 update（manifest 與依賴不變），說明衝突：

```
error: no versions of the required packages fit together; for 'q':
  c requires q `^1.0`
  p 2.0.0 requires q `^2.0`
  but version 1.0.0 of q is already chosen
  versions of q in the index: 1.0.0, 2.0.0
```

- 部分更新（`lake update p`）時，其他已鎖定的版本視為固定，只重解要更新的套件。

範例：根套件要求 `p`（任一版）與 `q ^1.0`；`p 2.0.0` 要求 `q ^2.0`、`p 1.0.0` 要求 `q ^1.0`。舊做法選 `p 2.0.0` 再警告 `q` 不符；現在選 `p 1.0.0` + `q 1.0.0`，全部成立。

## 範圍與限制

- 求解只看索引裡的資料。只寫在依賴 lakefile、索引沒列出的需求（例如 git 來源依賴的需求，或沒有 `deps` 的舊條目）看不到；這些照舊在解析後檢查並警告。
- 不是完整的 PubGrub：沒有衝突學習（learned clauses），最壞情況是指數時間。Lean 套件的依賴圖小，實際上不成問題；衝突說明取自第一個失敗分支，另列出也試過的版本。

## 程式碼

- `Lake/Load/Solve.lean`（新）：`Solve.solve`、`Conflict.explain`。
- `Lake/Load/Index.lean`：`Index.Dep`、`Version.deps`、`Index.candidates`（候選排序）。
- `Lake/Load/Resolve.lean`：`solveIndexDeps` 在 update 開頭求解；結果傳給每個依賴的 materialize。
- `Lake/Load/Materialize.lean`：`Dependency.materialize` 接受解出的版本。
- 測試 `tests/solve`：回溯、無衝突時選最新、無解說明、部分更新保留鎖定版本。
