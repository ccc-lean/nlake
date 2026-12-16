# P4：外部輸入追蹤（v0.4）

## 問題

Lake 判斷模組要不要重建，看的是 trace：原始碼、import 的模組、Lean 選項、參數等的雜湊。模組在編譯時讀到的**環境變數**不在 trace 裡。例如：

```lean
-- Config.lean
import Lean
elab "app_mode%" : term => do
  return Lean.mkStrLit ((← IO.getEnv "APP_MODE").getD "dev")
def mode : String := app_mode%
```

改了 `APP_MODE` 之後 `lake build` 會說一切都是最新的，留著舊值，只能 `lake clean`（全部重建）或手動改動原始檔。

## 做了什麼

套件與 `lean_lib`／`lean_exe` 設定新增 `trackEnv`：要追蹤的環境變數名稱。

```toml
name = "app"
trackEnv = ["APP_MODE"]          # 這個套件所有模組

[[lean_lib]]
name = "Native"
trackEnv = ["OPENSSL_DIR"]       # 只有這個 lib 的模組（加上套件層級的）
```

```lean
package app where
  trackEnv := #["APP_MODE"]
```

- 每個列出的變數以 `名稱=值` 或 `名稱 unset` 寫入模組 trace（設成空字串和沒設不一樣），變了就重建。套件與 lib 的清單會合併。
- 沒設定 `trackEnv` 時 trace 完全不變，現有專案與快取不受影響。
- 因為值進了 trace，產物快取（P3）會依值分開存：切回原來的值時直接從快取取回，不用重編。

## 外部檔案：不另加欄位

路線圖原本也打算加 `extraDepFiles`。查了之後發現 Lake 4.37 已經有 `input_file`／`input_dir` 目標，加上 lib 的 `needs`，就會併入該 lib 每個模組的 trace（`Lake/Build/Module.lean` 中的 `extraDepJob`）：

```toml
[[input_file]]
name = "schema"
path = "schema.json"
text = true            # 依文字內容雜湊（忽略換行符差異）

[[lean_lib]]
name = "Gen"
needs = ["schema"]
```

這已經是我們要的功能，再加一個欄位只會多一種寫法，所以只寫測試確認它有效，並在這裡記下用法。

## 程式碼

- `src/lake/Lake/Config/LeanConfig.lean`：`trackEnv` 欄位（套件、lib、exe 共用的 `LeanConfig`，TOML 與 Lean 設定自動支援）。
- `src/lake/Lake/Config/Package.lean`、`LeanLib.lean`、`Module.lean`：合併規則。
- `src/lake/Lake/Build/Module.lean`：把變數值加入模組 trace（`Module.trackEnv`）。
- 測試 `tests/lake/tests/trackEnv`：lib 層級只影響該 lib、空字串與未設定不同、套件層級影響全部、exe 層級、trace 檔記錄、`input_file` + `needs`。

## 驗證

`tests/lake/tests/trackEnv` 通過。測試中關閉產物快取（`LAKE_ARTIFACT_CACHE=false`），才能直接看到 trace 的判斷；開著快取時，切回舊值會從快取取回，這是預期行為。

## 限制

- 只追蹤明確列出的變數；Lake 無從得知模組實際讀了哪些。
- 影響的是 Lean 模組的編譯；`extern_lib`、C 目標等自訂目標若讀環境變數，需在自己的 target 裡處理。
