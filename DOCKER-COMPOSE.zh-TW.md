# 從原始碼以 Docker Compose 部署

根目錄的 [`docker-compose.yml`](docker-compose.yml) 從這份 checkout 建置 TeslaMate 與 Grafana 專案層，不拉取公開的 `teslamate/teslamate` 或 `teslamate/grafana` 成品。Grafana 仍使用 [`grafana/Dockerfile`](grafana/Dockerfile) 中以摘要固定的官方底層，再加入本專案的儀表板與資料來源設定。PostgreSQL 和 Mosquitto 維持使用公開官方映像，仍可用 `.env` 覆寫。

## 部署前

1. Clone 本專案，從 `main` 選擇要部署的提交。以 `git rev-parse HEAD` 查出完整 SHA，在 GitHub Actions 核對該 SHA 的 CodeQL、Trivy 原始碼和兩個成品掃描已完成，並查閱報告。PR 的測試合併提交不能取代要部署的 `main` 提交；不要用帶有未掃描變更的工作樹部署。
2. 第一次使用時，將 [`.env.example`](.env.example) 複製成 `.env`，填寫加密金鑰、資料庫密碼與 Grafana 密碼。既有部署請保留原先的金鑰、資料庫帳密及 Compose 專案名稱，以繼續使用原資料卷。`TESLAMATE_IMAGE`、`GRAFANA_IMAGE` 已不再適用；請勿提交 `.env`。
3. 依[官方 Fleet API 說明](website/docs/configuration/api.md#tesla-fleet-api)註冊自己的應用程式、完成區域 Partner 註冊與帳單保護。將 `TESLA_FLEET_CLIENT_ID` 和 `TESLA_FLEET_REGION` 交給 TeslaMate；不要將 Client Secret、Access Token、Refresh Token 或 Partner Token 寫入 TeslaMate 的 Compose 環境檔。
4. 確認 Docker Engine 和 Docker Compose 可用，且外部 `public-web` 網路已存在。若透過反向代理對外服務，請設定 HTTPS 和存取驗證。

## 本機建置與啟動

在儲存庫根目錄執行：

```sh
docker compose config --quiet
docker compose up -d
```

`pull_policy: build` 讓 Compose 使用目前的 checkout 建置兩個服務；未變更的建置層可用快取。也可用 `docker compose build teslamate grafana` 只建置而不啟動。首次建置仍可能下載官方底層映像與專案相依套件。

啟動後，可從瀏覽器開啟 `http://主機IP:4000`（TeslaMate）或 `http://主機IP:3000`（Grafana）。這兩個連接埠預設發布到主機的所有網路介面；若主機可從網際網路連入，請以防火牆限制來源，不要直接對外開放明文 HTTP。PostgreSQL 和 MQTT 不發布主機連接埠。

## 從舊部署升級到純 Fleet REST

先備份資料庫與現有加密金鑰，保留 Compose 專案名稱和資料卷。移除舊代理權杖及舊串流主機的組態；如果沿用自行撰寫的 Compose 檔，也要明確轉送新的 Fleet 環境鍵。`TESLA_AUTH_CLIENT_ID` 僅是過渡用別名，請改成 `TESLA_FLEET_CLIENT_ID`。不要將整份取權杖工具環境注入 TeslaMate。換成同一應用程式與區域核發的官方 Fleet 權杖後，再在頁面登入；舊介面核發的權杖不可互用。

預設不啟用遙測。即使資料庫已儲存單車串流設定，未啟用時仍用純 REST，不需更改資料庫或 Grafana 儀表板。若不需要對外 MQTT 狀態發布，可另外設定 `DISABLE_MQTT=true`。輪詢設定只在有明確用量考量時調整，詳見[執行期環境變數](website/docs/configuration/environment_variables.md)。

## 選用 Fleet Telemetry

[遙測部署指南](fleet-telemetry/README.md)說明獨立 MQTT 帳號、ACL、虛擬金鑰與公開 TCP／TLS 直通。**目前正式映像有未修補的高嚴重度通報，不要啟用遙測。** 等官方推出修補映像、核對摘要並完成兩架構掃描後，才依該指南安排啟動與實車驗收。

下列只驗證 Compose，不會啟動容器或輸出展開後的帳密：

```sh
docker compose --profile telemetry config --quiet
docker compose -f docker-compose.yml -f fleet-telemetry/compose.mqtt-acl.yml \
  --profile telemetry config --quiet
```

單獨使用 `telemetry` profile 不會掛載正式遙測組態。只有套用 MQTT ACL 覆寫檔與明確啟用訂閱才形成完整路徑；不要用預設匿名 broker 接收遙測。`DISABLE_MQTT` 僅影響狀態發布，不會關閉獨立的遙測訂閱。實車與外部操作請由操作者依[簽核清單](docs/fleet-api/real-car-signoff.zh-TW.md)逐項驗證。

## 掃描範圍

掃描由 PR／`main` 的 CI 執行，Compose 啟動時不會重新掃描，也不需安裝本機掃描工具。Trivy 檢查來源依賴、Dockerfile 設定，以及 CI 從相同提交建好的兩個成品映像（包括可辨識的 Grafana 底層套件）。報告位置見 [CI 品質與安全檢查](.github/ci-security.zh-TW.md)。

CI 不會掃描 Grafana 上游 Go／TypeScript 原始碼、探測線上介面，或保證不同平台及時間重建的映像與 CI 成品完全相同。掃描成功代表檢查有執行，不代表沒有告警；這個設定也不會自行阻擋合併或啟動。
