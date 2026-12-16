# P9：索引記錄預建產物（v0.9）

## 做了什麼

索引的版本條目可以列出預建產物（`builds`）：某個 Lean 版本、某個平台上建好的 `.lake/build` 壓縮檔（`lake pack` 產生的格式）。依賴從索引解析時，Lake 把符合目前 Lean 版本與平台的那一份 URL 記進 manifest（`buildUrl`），建置時先下載解開，失敗才從原始碼建置。

```json
"builds": [
  {"toolchain": "leanprover/lean4:v4.37.0", "platform": "darwin_aarch64",
   "url": "https://github.com/ccc-lean/index/releases/download/builds/batteries-4.37.0-darwin_aarch64.tar.gz"}
]
```

- 平台名稱用 Lean release／elan 的寫法：`darwin_aarch64`、`darwin`、`linux`、`linux_aarch64`、`windows`，或 `any`（`platformIndependent` 的套件）。不用 `System.Platform.target`，因為它含 OS 版本（如 `arm64-apple-darwin24.6.0`），macOS 升級就對不上。
- 下載與解開沿用 Lake 原本抓 GitHub release 建置的機制（`fetchBuildArchive`）：以 URL 為 trace，解開到依賴的 `.lake/build`；依賴已有 `.lake/build` 時不覆蓋。
- 發佈：`lake pack` 產生壓縮檔、上傳到任何可下載的位置（例如 `lake upload <tag>` 傳到 GitHub release），再 `lake publish --index <索引> --build <URL>`。版本本身不可變，但 `builds` 可以事後追加（同一 Lean 版本與平台只能有一份）。

## 實測：真的 batteries

batteries v4.37.0 在 macOS arm64 上建好、`lake pack`（39 MB），上傳到 [`ccc-lean/index` 的 `builds` release](https://github.com/ccc-lean/index/releases/tag/builds)，再用 `lake publish --tag v4.37.0 --index … --build <URL>` 寫進預設索引（`lake publish` 對真實的上游 repo 也能用：檢查 tag 在 origin 上、指向 HEAD）。之後在一個新專案：

```bash
lake add batteries     # manifest 記下 buildUrl
lake build             # 40 秒（含下載 39 MB），batteries 的 203 個模組一個都沒編
```

完成標準「依賴 batteries 的新專案第一次建置時不重編 batteries」達成（目前只有 darwin_aarch64 的建置；其他平台照同樣方式加入 `builds` 即可）。

## 順帶修正

- **下載卡住會永遠等下去**：第一次實測時，下載在 31 MB 處連線停住，curl 沒有逾時，建置等了 17 分鐘才因錯誤改從原始碼建置。Lake 的 `download` 加上 `--connect-timeout 30 --speed-limit 1024 --speed-time 60`（低於 1 KB/s 持續一分鐘就放棄）與 `--retry 5 -C -`（重試時從中斷處續傳）。這也適用於 Reservoir、GitHub release 與產物快取的下載。

- **索引每次執行抓一次**：原本 60 秒內抓過就不再抓，剛發佈的版本（或剛加的 `builds`）在一分鐘內的 `lake update` 會看不到。改成每個 Lake 程序抓一次（一次 update 解析多個依賴時只抓一次）。

## 程式碼

- `Lake/Load/Index.lean`：`Index.Build`、`Version.builds`、`Index.platform`、`Version.buildUrl?`。
- `Lake/Load/Manifest.lean`：`PackageEntry.buildUrl?`（JSON `buildUrl`）。
- `Lake/Load/Materialize.lean`：選中版本時記下 `buildUrl`。
- `Lake/Load/Config.lean`、`Load/Resolve.lean`、`Load/Package.lean`、`Config/Package.lean`：`indexBuildUrl?` 從 manifest 傳到 `Package`。
- `Lake/Build/Package.lean`：有 `indexBuildUrl?` 的依賴走 release 建置的下載流程。
- `Lake/Build/Actions.lean`：`download` 的逾時與續傳。
- `Lake/CLI/Deps.lean`、`Main.lean`、`Help.lean`：`lake publish --build <url>`。
- 測試 `tests/index`：`lake pack` → `lake publish --build file://…` → 另一個專案 `lake update` 記下 `buildUrl`、`lake build` 只編自己的模組，依賴的 `.olean` 來自壓縮檔。
