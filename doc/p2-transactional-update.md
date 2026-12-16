# P2：交易式 `lake update`（v0.2）

## 問題

官方 Lake 的 `lake update` 直接在 `.lake/packages` 裡逐一 checkout 依賴，全部成功後才寫 manifest。中途失敗（某個 rev 不存在、網路斷掉、設定檔錯誤）時：

- 已經處理過的依賴停在新的 commit，manifest 卻還是舊的，兩者對不上；
- 新加入的依賴目錄留在 `.lake/packages`；
- manifest 用一般寫入，程序被中斷可能留下寫一半的檔案；
- 兩個 `lake update` 同時跑會互相踩到。

## 做了什麼

- **快照與回滾**：update 開始前記下 manifest、根目錄的 `lean-toolchain`、`.lake/packages` 裡有哪些目錄、各 git 依賴的 HEAD。materialize 或寫 manifest 任何一步失敗，就：
  - 刪掉這次才出現的套件目錄；
  - 把各依賴 checkout 回原本的 HEAD（`git clean` 掉殘留檔案）；
  - 還原 manifest 與 `lean-toolchain`（原本不存在就刪掉）。
  - 回滾的每一步各自處理，某一步失敗只警告，其餘照做。
- **原子寫入**：`lake-manifest.json` 先寫到 `<檔名>.<pid>.tmp` 再 rename（`Lake.writeFileAtomic`）。
- **update 鎖**：`.lake/update.lock`，第二個 `lake update` 會等待並提示「waiting for prior `lake update` invocation」。工具鏈更新而經由 elan 重新啟動的 Lake 透過 `LAKE_UPDATE_LOCKED` 沿用同一把鎖，結束時釋放。
- `post_update` hook 不在回滾範圍：hook 在 manifest 寫好之後才執行，屬於 update 已成功之後的額外動作（例如下載快取）。

## 程式碼

- `src/lake/Lake/Load/Resolve.lean`：`UpdateSnapshot`（take / restore）、`Workspace.updateAndMaterialize` 加上鎖與回滾、`exitUpdate`。
- `src/lake/Lake/Util/IO.lean`：`writeBinFileAtomic`、`writeFileAtomic`。
- `src/lake/Lake/Load/Manifest.lean`：`Manifest.save` 改為原子寫入。
- `src/lake/Lake/Util/Lock.lean`：等待訊息可指定指令名稱。
- 測試：`tests/lake/tests/updateRollback`。

## 驗證

同一個情境：工作區原本依賴 `dep`（已鎖定），`dep` 有了新 commit，lakefile 又加了 `other` 和一個不存在的 `bad`。依賴是倒序處理的，所以 `dep` 先被更新、`other` 先被 clone，最後 `bad` 失敗。

| 失敗後的狀態 | 官方 Lake 4.37.0 | lake-plus |
|---|---|---|
| `lake update` 結束碼 | 1 | 1 |
| manifest 未變 | 是 | 是 |
| `dep` 的 HEAD 與 manifest 一致 | **否**（停在新 commit） | 是 |
| `.lake/packages` | `bad dep other`（殘留） | `dep` |

## 其他（這一版一併修正）

- `tests/lake/lakefile.toml` 設 `bootstrap = true`：照 Lean 核心的方式建置 Lake，符號名稱不帶套件前綴（`initialize_Lake` 而非 `initialize_lake_Lake`），執行檔與 `libLake_shared` 才能直接替換工具鏈裡的版本。bootstrap 建置從 `.lake/build/include` 找 `lean/lean.h`，`install.sh` 會把它連到工具鏈的標頭。
- `install.sh` 重新連結 `libLake_shared.dylib`（含 `Lake` 與 `LeanExport`）。之前只換執行檔與 `.olean`，`precompileModules` 載入 Lake 的模組時會因版本不符而崩潰。
- git 鏡像：完整 sha 已在工作區副本自己的物件裡（例如鏡像建立以前抓的）時，直接 checkout，不連網。
