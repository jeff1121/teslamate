# 從原始碼以 Docker Compose 部署

根目錄的 [`docker-compose.yml`](docker-compose.yml) 從這份 checkout 建置 TeslaMate 與 Grafana 專案層，不拉取公開的 `teslamate/teslamate` 或 `teslamate/grafana` 成品。Grafana 仍使用 [`grafana/Dockerfile`](grafana/Dockerfile) 中以摘要固定的官方底層，再加入本專案的儀表板與資料來源設定。PostgreSQL 和 Mosquitto 維持使用公開官方映像，仍可用 `.env` 覆寫。

## 部署前

1. Clone 本專案，從 `main` 選擇要部署的提交。以 `git rev-parse HEAD` 查出完整 SHA，在 GitHub Actions 核對該 SHA 的 CodeQL、Trivy 原始碼和兩個成品掃描已完成，並查閱報告。PR 的測試合併提交不能取代要部署的 `main` 提交；不要用帶有未掃描變更的工作樹部署。
2. 第一次使用時，將 [`.env.example`](.env.example) 複製成 `.env`，填寫加密金鑰、資料庫密碼與 Grafana 密碼。既有部署請保留原先的金鑰、資料庫帳密及 Compose 專案名稱，以繼續使用原資料卷。`TESLAMATE_IMAGE`、`GRAFANA_IMAGE` 已不再適用；請勿提交 `.env`。
3. 確認 Docker Engine 和 Docker Compose 可用，且外部 `public-web` 網路已存在。若透過反向代理對外服務，請設定 HTTPS 和存取驗證。

## 本機建置與啟動

在儲存庫根目錄執行：

```sh
docker compose config --quiet
docker compose up -d
```

`pull_policy: build` 讓 Compose 使用目前的 checkout 建置兩個服務；未變更的建置層可用快取。也可用 `docker compose build teslamate grafana` 只建置而不啟動。首次建置仍可能下載官方底層映像與專案相依套件。

啟動後，可從瀏覽器開啟 `http://主機IP:4000`（TeslaMate）或 `http://主機IP:3000`（Grafana）。這兩個連接埠預設發布到主機的所有網路介面；若主機可從網際網路連入，請以防火牆限制來源，不要直接對外開放明文 HTTP。PostgreSQL 和 MQTT 不發布主機連接埠。

## 掃描範圍

掃描由 PR／`main` 的 CI 執行，Compose 啟動時不會重新掃描，也不需安裝本機掃描工具。Trivy 檢查來源依賴、Dockerfile 設定，以及 CI 從相同提交建好的兩個成品映像（包括可辨識的 Grafana 底層套件）。報告位置見 [CI 品質與安全檢查](.github/ci-security.zh-TW.md)。

CI 不會掃描 Grafana 上游 Go／TypeScript 原始碼、探測線上介面，或保證不同平台及時間重建的映像與 CI 成品完全相同。掃描成功代表檢查有執行，不代表沒有告警；這個設定也不會自行阻擋合併或啟動。
