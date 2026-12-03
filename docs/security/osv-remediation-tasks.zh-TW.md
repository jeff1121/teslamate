# OSV 九筆相依告警工作清單

依[修復計畫](osv-remediation-plan.zh-TW.md)執行。**2026-12-03：網站七筆已透過 [PR #4](https://github.com/jeff1121/teslamate/pull/4) 合併，並通過 `main` 的 OSV 全量核對。** 兩筆 Cloak 尚未修補，維持開啟。

## 基線

- [x] **B1｜固定範圍。** 基線為 `main` 的 `f7bf6e2e790bf8a4fa4bd2b79a77f105809ab389`，[同提交的 GitHub OSV 全量掃描](https://github.com/jeff1121/teslamate/actions/runs/46903763005)成功執行，九筆告警仍開啟。各 CVE 與起始鎖版見[修復計畫](osv-remediation-plan.zh-TW.md#範圍與修補目標)。本機基線 OSV 回報 9 筆，Trivy 來源掃描回報 8 筆漏洞。

## 網站修補：七筆

- [x] **W1｜`websocket-driver` 五筆。** `CVE-2026-140001`、`CVE-2026-140002`、`CVE-2026-140003`、`CVE-2026-140004`、`CVE-2026-140005`。只覆寫 `sockjs@0.3.24` 對 driver 的版本限制；`faye-websocket` 原有限制已接受新版。實際只解析到 `0.8.3`，符合 `0.8.1` 下限；連帶更新其相依 `websocket-extensions` 至 `0.3.0`。
- [x] **W2｜`ws` 一筆。** `CVE-2026-140009`。既有 8.x 覆寫下限提高至 `8.23.0`，不擴大覆寫範圍；`webpack-dev-server` 與 `webpack-bundle-analyzer` 都解析到 `8.23.1`。
- [x] **W3｜`terser` 一筆。** `CVE-2026-140012`。兩條 `html-minifier-terser` 路徑與 `terser-webpack-plugin` 都解析到 `5.51.4`，符合 `5.51.3` 下限；沿用現有 5.x 限制，不加覆寫。
- [x] **W4｜乾淨建置驗收。** 獨立子代理驗證後，用全新無外網的 Node `20.20.2`／npm `10.8.2` 容器再跑 `npm ci`（保留安裝生命週期與 dev 相依）、`npm ls websocket-driver ws terser --all`、`npm run build`。確認 `build/index.html`、Docusaurus 開發首頁直接回傳 HTTP 200、開發伺服器 `/ws` 收到正常通知，以及 SockJS 連線、文字回傳與重連。`package.json` 通過 Prettier 檢查，兩個網站檔通過 `git diff --check`。
- [x] **W5｜網站重掃與交付。** OSV `2.7.1` 和 Trivy `0.70.0` 本機重掃均確認網站七筆從 7 降至 0，無新增漏洞回報；保留原有 dev 相依及掃描設定。[PR #4](https://github.com/jeff1121/teslamate/pull/4) 只納入兩個網站檔，32 項 GitHub 檢查通過，3 項按條件略過，已合併。

## Elixir：兩筆 Cloak 告警

- [ ] **C1｜`CVE-2026-95105`。** [`TeslaMate.Vault`](../../elixir/lib/teslamate/vault.ex#L80) 只登錄 AES-GCM，查核的原始碼及權杖遷移未見受影響的 AES-CTR 路徑。用假金鑰的隔離測試通過，仍缺正式部署的來源 SHA、產物識別與實際模式證據；`cloak` 仍是 `1.1.4`。
- [ ] **C2｜`CVE-2026-94206`。** [`TeslaMate.Auth.Tokens`](../../elixir/lib/teslamate/auth/tokens.ex#L10) 與歷史遷移使用 `Cloak.Ecto.Binary`，查核範圍未見公告所指的 PBKDF2 欄位。假資料的 Binary 往返測試通過，仍缺正式部署的 schema 與相依證據；`cloak_ecto` 仍是 `1.3.0`。
- [ ] **C3｜分別決定兩筆處置。** 兩筆暫列「待部署驗證／修補」。鎖定檔仍被 OSV 命中，維持開啟。若維護者核實正式部署未使用受影響功能，再審閱是否列「不適用」；若確有使用，獨立規劃修補，資料遷移及備份／還原驗證須另行批准。

## 遠端驗收

- [x] **G1｜核對合併後的 `main`。** `447110dbca1c7c4be16204a6004b99a7644c9cd0` 的 [OSV 全量掃描](https://github.com/jeff1121/teslamate/actions/runs/47027037388)成功。核對同提交的 SARIF：七筆網站 CVE 均未回報，只剩兩筆 Cloak。
- [ ] **G2｜最終結案。** 七筆網站已修補並完成遠端驗收；待 `C3` 確認兩筆 Cloak 的部署適用性或修補後，才完成九筆結案。不手動更改告警狀態、掃描規則或合併門檻。

## 本機驗收證據

- 以基線提交建立隔離候選。第一輪子代理核對鎖定檔時發現 npm 順帶移除了 12 筆 SWC 的 `libc` 選擇條件；保留原值後，最終鎖定檔只更新四個必要的套件紀錄。獨立驗收及主流程重測均通過，套用到工作樹的兩檔與受測版本逐位元相同。
- 最終 `website/package-lock.json` SHA-256：`4ea7f78fff50d29a3faa46cbfb961ad4930f8c656955cf0f5282a34feb6c83ca`。相依差異、驗收與掃描摘要見 [PR #4 說明](https://github.com/jeff1121/teslamate/pull/4)。
- OSV 全來源漏洞回報 **9 → 2**，只剩本輪兩筆 Cloak。Trivy 來源漏洞回報 **8 → 1**，剩下未納入本輪的 `CVE-2026-56812`（Elixir 前端資產的 npm 鎖定檔）。六筆既有 Dockerfile 組態回報未變；Trivy 仍對 `grafana/Dockerfile.dockerignore` 回報解析錯誤，另有一條需較新版本的組態規則被略過。本機未重建或掃描產品映像。
- Vault 以既有本機映像、無網路／資料卷及假金鑰重測。第一次重跑被隔離檔案大小限制中止（結束碼 `153`／`SIGXFSZ`），重新設置有限的測試容器上限後通過；未更動應用程式、金鑰或資料。該映像沒有可核對的來源修訂標籤，不作為正式部署的證明。
