# OSV 九筆相依告警修復計畫

**狀態（2026-12-03）：網站七筆已修補，[PR #4](https://github.com/jeff1121/teslamate/pull/4) 已合併，[合併後 `main` 的 OSV 全量掃描](https://github.com/jeff1121/teslamate/actions/runs/47027037388)確認七筆不再回報。** 兩筆 Cloak 仍待核對正式部署，未手動更改告警狀態。九筆基線已在 `main` 提交 `f7bf6e2e790bf8a4fa4bd2b79a77f105809ab389` 核對；實測證據見[工作清單](osv-remediation-tasks.zh-TW.md)。該相依修補未處理 Trivy 回報的 Phoenix，也未變更 OAuth、Compose 或掃描政策。

## 範圍與修補目標

| 告警                                                                 | 分級 | 鎖定套件                 | 公告第一個修補版本／處理方式                                 |
| -------------------------------------------------------------------- | ---- | ------------------------ | ------------------------------------------------------------ |
| [CVE-2026-140004](https://github.com/advisories/GHSA-v36f-rjg3-3v46) | 嚴重 | `websocket-driver 0.7.5` | `0.8.0`                                                      |
| [CVE-2026-140001](https://github.com/advisories/GHSA-7487-9gcw-9w8w) | 高   | `websocket-driver 0.7.5` | `0.8.1`                                                      |
| [CVE-2026-140002](https://github.com/advisories/GHSA-v674-7268-hvqh) | 高   | `websocket-driver 0.7.5` | `0.8.1`                                                      |
| [CVE-2026-140003](https://github.com/advisories/GHSA-c4gv-fww2-jp3r) | 高   | `websocket-driver 0.7.5` | `0.8.0`                                                      |
| [CVE-2026-140005](https://github.com/advisories/GHSA-9g4r-f5gq-qjrr) | 高   | `websocket-driver 0.7.5` | `0.8.0`                                                      |
| [CVE-2026-140009](https://github.com/advisories/GHSA-37g9-w4hg-h9qr) | 高   | `ws 8.21.0`              | `8.23.0`（目前的 8.x 分支）                                  |
| [CVE-2026-140012](https://github.com/advisories/GHSA-6jpm-p5cq-9q44) | 中   | `terser 5.46.1`          | `5.51.3`（目前的 5.x 分支）                                  |
| [CVE-2026-95105](https://cna.erlef.org/cves/CVE-2026-95105.html)     | 高   | `cloak 1.1.4`            | 公告未列可直接升級的修補版；先確認是否啟用受影響的 AES-CTR。 |
| [CVE-2026-94206](https://cna.erlef.org/cves/CVE-2026-94206.html)     | 中   | `cloak_ecto 1.3.0`       | 公告未列 `cloak_ecto` 的修補版；先確認是否使用 PBKDF2 欄位。 |

分級是告警標示，不是對正式環境可利用性的判定。三個 npm 最低修補目標 `0.8.1`、`8.23.0`、`5.51.3` 已確認在公開 Registry 有發行。

## 第一組：網站相依套件（七筆）

1. **先處理 `websocket-driver` 五筆。** 一次把所有受影響的解析版本升到至少 `0.8.1`；`0.8.0` 不足以涵蓋兩筆高風險告警。先找允許修補版的相容上游更新。現行 `faye-websocket` 的條件允許新版，但 npm Registry 的 `sockjs 0.3.24` 仍要求 `^0.7.4`。如果沒有可接受的上游版本，只對需要的 `sockjs` 相依路徑採用有限的 `overrides`，確認沒有留下舊版，並驗證開發伺服器正常運作。若覆寫不相容，記錄阻礙後另做上游升級，不強行合併。
2. **同批更新 `ws` 和 `terser`。** [`website/package.json`](../../website/package.json) 已有 `ws` 的 8.x 覆寫；在確認其既有用途後，將目前 8.x 的最低可接受版本提高到 `8.23.0`，不額外擴大跨主要版本的覆寫範圍。`terser` 優先在現有 5.x 相依限制內更新 [`package-lock.json`](../../website/package-lock.json) 到至少 `5.51.3`。檢查全部解析位置，而不是只檢查最上層的一個版本。
3. **網站獨立交付。** 實作時從最新、乾淨的 `main` 起分支，維持儲存庫指定的 Node 環境，使用 npm 重新產生鎖定檔；只保留與修補相關的 manifest 和 lockfile 變更。不手改鎖定檔的套件完整性欄位，不用 `npm audit fix --force`，也不忽略開發相依。以乾淨環境的 `npm ci`、`npm ls`、`npm run build` 和正常的網站開發連線驗收。

七筆都在 `website/` 的來源依賴，不表示正式 TeslaMate 容器一定使用相同套件。第一個修補 PR 只改網站相依套件，不混入 Elixir 或部署設定。

## 第二組：Cloak 適用性與必要修補（兩筆）

可與網站更新並行查核，不預先關閉告警。

- **CVE-2026-95105：** [`vault.ex`](../../elixir/lib/teslamate/vault.ex#L37) 的 `default_cipher/1` 使用 AES-GCM，`init/1` 也會重設 `:ciphers` 為該模式。對照實際部署提交、是否另有自訂 Vault，以及是否存在仍允許讀取舊 CTR 資料的路徑。先用假金鑰驗證正常的加解密與已登錄的 cipher；不使用真實權杖。若發現受影響的 CTR 用法，再依官方建議另做備份與重新加密計畫，轉到 AES-GCM 並移除 CTR。生產資料和加密金鑰不在本輪授權範圍內。
- **CVE-2026-94206：** 目前查到的是 `Cloak.Ecto.Binary`，須確認實際部署沒有使用公告所指的 `Cloak.Ecto.PBKDF2`／`Cloak.Fields.PBKDF2`。若確實用到，採經審查的上游修正或相容替代方案，並獨立規劃既有資料轉換；若安全修補或轉換方式未就緒，保持待修狀態。

兩筆要各自留下證據與結論：**已修補、已證實不適用、或仍待驗證／修補**。已證實不適用的版本仍可能被鎖定檔掃描命中，這不等於套件已升版，也不等於可自行忽略。若要求鎖定檔本身不再命中，仍需等相容的修補發行或另行驗證替代套件。

## 驗收與關閉條件

- 網站七筆：在修補提交上確認鎖定檔與安裝結果只有已修補版本，正常建置與測試通過，並使用原有 OSV／Trivy 設定重掃。合併後以該 `main` 提交的**全量掃描**逐一核對七個 CVE；PR 差異掃描通過或掃描被略過，都不能當作舊告警已清除的證據。
- Cloak 兩筆：各有實際部署版本、程式碼定位與測試證據。任何「不適用」處置要由維護者審閱；若實際受影響而未修補，不關閉，也不加入全域忽略或降低門檻。
- 網站更新若造成不相容，先停止合併並隔離該更新，重新選版本或方案。若未來需要資料遷移，其備份、還原測試與上線批准須另行完成。

執行順序、相依條件及每項證據見[工作清單](osv-remediation-tasks.zh-TW.md)。

參考：[npm `overrides`](https://docs.npmjs.com/cli/configuring-npm/package-json#overrides) · [npm `ci`](https://docs.npmjs.com/cli/commands/npm-ci) · [儲存庫 CI 安全檢查](../../.github/ci-security.zh-TW.md)
