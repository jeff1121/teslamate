# Fleet API 與 Fleet Telemetry 遷移驗收

對應 Epic #6。程式與自動化驗證可在本機完成；外部註冊、正式部署及實車結果必須由操作者簽核。一般部署採[官方 Fleet REST](../../website/docs/configuration/api.md#tesla-fleet-api)，相關名詞與邊界定義見[領域術語對照](domain-glossary.zh-TW.md)。選用遙測尚有[映像安全門檻](../../fleet-telemetry/README.md)，不要因本機測試通過就啟用。

## 逐波交付

| Issue | 本機交付與驗證重點                                                                                                                                      |
| ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| #7    | 自行註冊的 Razor Pages 權杖工具、可選定位授權、一次性結果與安全 Cookie；HTTP 模擬測試 23 項。                                                           |
| #8    | 集中 Fleet 區域及主機與 Finch 設定、移除 Proxy 授權中介層。缺 Client ID 不送刷新請求，舊 `TOKEN` 不覆蓋 Bearer。                                        |
| #9    | 可選遙測 profile、固定官方映像摘要、TLS Passthrough 範本、MQTT 專用帳號與 ACL；靜態檢查未啟動容器。                                                     |
| #10   | 官方表單刷新、權限與區域檢查、401 單飛和冷卻；認證日誌與錯誤不呈現原始權杖。                                                                            |
| #11   | VIN／清單分頁、定位 403 單車降級、402／412／421／429 等退避、用量與資料列防護；完整 Elixir CI 1226 項。                                                 |
| #12   | 獨立遙測訂閱、每車聚合、靜默回退、SRTM 寫入與摘要、移除舊 WebSocket。已合入 `ce17a3fa`，完整 CI 1271 項。                                               |
| #13   | Fleet 登入、設定及繁體中文，辨識帳號／單車定位權限，保留車輛重載；新增定位、402 與 SRTM 特徵化。已合入 `d7aea1af`，完整 CI 1284 項，Grafana SQL 10 項。 |

## #14 第一部分：本機自動化與文件

- [x] 主 Compose 明列 Fleet Client ID、區域、進階主機／連線池、輪詢與對外 MQTT 發布選項；不轉送整份環境檔或 `Tesla-oauth` Client Secret。更新快速入門、部署說明、網站文件與範本。
- [x] 交付[實車端到端簽核清單](real-car-signoff.zh-TW.md)（明確區分純 Fleet REST 先行項目與受阻擋遙測項目，所有實車結果預設未測）與[領域術語對照](domain-glossary.zh-TW.md)。
- [x] 以 `7ac24913` 為驗證快照：.NET 建置 0 警告／0 錯誤、23 項測試；Elixir 嚴格編譯通過、`mix ci` 1284 項、Dialyzer 0 項，Grafana SQL 10 項。資料庫遷移與 Grafana 儀表板檔不變。
- [x] Compose 預設、`telemetry` profile、認證覆寫檔皆通過 `config --quiet`；以合成環境核對必需的 Fleet 鍵確實傳入 TeslaMate，沒有傳入代理權杖或 `Tesla-oauth` Client Secret。未啟動容器。
- [x] 全庫 `treefmt`、typos、REUSE 與 Docusaurus 本機建置通過，未發佈網站。`elixir/lib/` 和 `elixir/config/` 指定 Owners／Proxy／WebSocket 路徑無匹配。Rust 離線測試 11 項、Clippy 通過；workflow 離線 zizmor 無未抑制通報（14 筆抑制）。
- [x] 本機 CodeQL 的 Actions、JavaScript、Rust 各 0 項；以相同離線基線比對，OSV 既有 2 項、Trivy 既有相依 1 項及設定 4 項，均無新增。這是原始碼與相依設定的比較，不表示沒有既存問題。
- [x] 在 `aceb6452` 複驗三份根目錄 Compose 組態及三份網站範例（Docker、Traefik、Apache）。網站範例在合成測試中只將 Fleet Client ID／區域交給 TeslaMate，缺部署映像時不會回退上游 `latest`，不啟動遙測。Docusaurus、全庫格式／拼字／授權檢查與離線安全基線比對重驗通過；與完整程式驗證快照相比，僅 Markdown／MDX 有變動。

本機未啟動 Docker 引擎，**未建置或掃描 TeslaMate／Grafana 完整成品映像**，也未上傳 SARIF；且本機未安裝 Nix，尚未執行 `nix_test` 與 `Update Nix hashes`（因 `#12` 移除 `:websockex` 變更了 `elixir/mix.exs` 與 `elixir/mix.lock`，`nix/flake-modules/package.nix` 的 `mixFodDeps` 雜湊待 PR 觸發 `Update Nix hashes` 工作流程產生修補後再更新重驗）。實際部署前仍需在部署提交的遠端 CI 查驗成品與完整檢查。本次另有已確認的官方 Fleet Telemetry 映像安全門檻，不隨原始碼驗證通過而解除。

## #14 第二部分：由操作者簽核

正式部署前需在自己的受控環境確認 Partner 註冊、虛擬金鑰、伺服器 TLS、授權、帳單與長期刷新。啟用遙測前還需要通過映像重新掃描；合成 MQTT、假回應或僅能解析的 Compose 都不能替代實車證據。詳見[實車端到端簽核清單](real-car-signoff.zh-TW.md)。

- [ ] 純 Fleet REST 實車簽核（`P1` 排除虛擬金鑰配對、`A1`、`A2`、`A3`、`Q1`，以及 `T3` 純 REST 相容子句）。
- [ ] 待官方 `tesla/fleet-telemetry` 發布修補 `CVE-2026-84782` 的新版本、核對摘要並通過 amd64／arm64 映像掃描後，完成遙測實車簽核（`P1` 虛擬金鑰配對、`P2`、`T1`、`T2`，以及 `T3` 遙測互動子句）。
