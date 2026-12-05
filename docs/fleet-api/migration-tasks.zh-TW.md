# Fleet API 與 Fleet Telemetry 遷移驗收

對應 Epic #6。程式與自動化驗證可在本機完成；外部註冊、正式部署及實車結果必須由操作者簽核。一般部署採[官方 Fleet REST](../../website/docs/configuration/api.md#tesla-fleet-api)。選用遙測尚有[映像安全門檻](../../fleet-telemetry/README.md)，不要因本機測試通過就啟用。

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
- [x] 交付[實車端到端簽核清單](real-car-signoff.zh-TW.md)，所有實車結果預設未測。
- [ ] 在同一最終提交驗證 .NET 建置及測試、Elixir 嚴格編譯、`mix ci`、Dialyzer 與 Grafana SQL。
- [ ] 驗證 Compose 預設、`telemetry` profile、認證覆寫檔；只做 `config --quiet`，不啟動容器。
- [ ] 全庫 `treefmt`、typos、REUSE、網站建置及指定 Owners／Proxy 執行路徑靜態檢查。
- [ ] 比對 CodeQL、OSV、Trivy 與本機基線；區分既存與新增通報，未掃描項目不記為通過。

## #14 第二部分：由操作者簽核

正式部署前需在自己的受控環境確認 Partner 註冊、虛擬金鑰、伺服器 TLS、授權、帳單與長期刷新。啟用遙測前還需要通過映像重新掃描；合成 MQTT、假回應或僅能解析的 Compose 都不能替代實車證據。詳見[實車端到端簽核清單](real-car-signoff.zh-TW.md)。
