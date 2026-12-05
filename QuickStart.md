# Docker Compose 快速入門

本指南使用儲存庫根目錄的 [`docker-compose.yml`](docker-compose.yml)。請先安裝 Git、Docker Engine 和 Docker Compose V2。TeslaMate 與 Grafana 專案層會從你下載的 checkout 建置；Grafana 使用固定摘要的官方底層，PostgreSQL 與 Mosquitto 使用公開官方映像。

## 1. 取得要部署的版本

Clone 本儲存庫並進入根目錄。選擇你信任、已完成 CI 檢查的 `main` 提交，不要部署帶有未掃描修改的工作樹。

```sh
git status --short
git rev-parse HEAD
```

在 GitHub Actions 用完整 SHA 核對 CodeQL、Trivy 來源掃描和 TeslaMate／Grafana 成品掃描，並查看報告。請核對**要部署的 `main` 提交**，不能用 PR 的測試合併提交代替；詳見 [CI 品質與安全檢查](.github/ci-security.zh-TW.md)。

## 2. 設定 `.env`

如果還沒有 `.env`，從 [`.env.example`](.env.example) 複製一份。不覆蓋既有檔案，也不要提交 `.env`。

```sh
test -e .env || cp .env.example .env
```

| 變數                | 填寫方式                                                                    |
| ------------------- | --------------------------------------------------------------------------- |
| `TM_ENCRYPTION_KEY` | 填入安全的隨機金鑰。首次部署可用 `openssl rand -hex 32` 產生，並妥善保管。  |
| `TM_DB_PASS`        | 為 PostgreSQL 設定強密碼；TeslaMate 與 Grafana 的資料來源使用這個密碼連線。 |
| `GRAFANA_PW`        | 為 Grafana 管理員另設一個強密碼，不要與資料庫密碼共用。                     |

上表三項都必須設定，不能留空。要記錄車輛時，先完成[官方 Fleet 應用程式、Partner 註冊與帳單設定](website/docs/configuration/api.md#tesla-fleet-api)，再填 `TESLA_FLEET_CLIENT_ID` 和 `TESLA_FLEET_REGION`（預設 `na`）。匯入模式不必提供 Fleet Client ID；Client Secret 只供 `Tesla-oauth` 使用，Access Token 和 Refresh Token 則只貼到登入頁，不寫入這份 `.env`。

`POSTGRES_IMAGE` 和 `MOSQUITTO_IMAGE` 未設定或留空時，Compose 會採用對應的公開映像。

> 既有部署請沿用原本的加密金鑰、帳密及 Compose 專案名稱，才能繼續使用既有資料卷。修改 `.env` 不會重設已初始化的 PostgreSQL 或 Grafana 帳密；更換 PostgreSQL 主版本前也要先規劃資料遷移。

## 3. 準備 `public-web` 網路

這是外部 Docker 網路，即使你只透過主機連接埠存取，也必須先存在。已有 `public-web` 就沿用；若尚未建立且這是新部署，執行一次：

```sh
docker network create public-web
```

## 4. 建置並啟動

在儲存庫根目錄執行：

```sh
docker compose config --quiet
docker compose up -d
docker compose ps
```

Compose 會從本機建置 TeslaMate 和 Grafana 專案層，並可重用未變更的建置快取。安全掃描在 PR／`main` 的 CI 執行，不會在每次啟動時重跑。若只想建置不啟動，執行 `docker compose build teslamate grafana`。

## 5. 開啟網頁

### 從可信的區域網路存取

根目錄的 Compose 已發布 TeslaMate 的 `4000:4000` 與 Grafana 的 `3000:3000`，不需另外建立連接埠覆寫檔。

- TeslaMate：`http://主機IP:4000`
- Grafana：`http://主機IP:3000`

這兩個連接埠會發布在主機的所有網路介面。請先確認防火牆將來源限制在可信網段，不要把明文 HTTP 直接開放到公網。PostgreSQL 和 MQTT 不發布主機連接埠；`public-web` 網路仍須先建立。

Grafana 已停用匿名存取。新部署請用 `GRAFANA_USER`（預設 `admin`）和 `GRAFANA_PW` 登入；既有資料卷則使用原帳密。

### 透過 HTTPS 反向代理

讓反向代理容器加入 `public-web`，設定 HTTPS、存取驗證及下列轉發目標。使用代理不會自動隱藏 `4000` 和 `3000`，仍須限制直接連入主機連接埠。

| 服務      | 反向代理轉發到          |
| --------- | ----------------------- |
| TeslaMate | `http://teslamate:4000` |
| Grafana   | `http://grafana:3000`   |

## 6. 登入並確認開始記錄

依隨附的 [`Tesla-oauth` 說明](Tesla-oauth/README.md)用自己的 Fleet 應用程式取得權杖。核對一次性結果頁的請求區域、核准權限與效期，再把兩組權杖貼到自己的 TeslaMate 登入頁。若缺少 Client ID，登入頁會指出 `TESLA_FLEET_CLIENT_ID`，填好後重新部署 TeslaMate。預設包含 `vehicle_location`；不需定位時，先在取權杖工具設定 `TeslaOAuth__IncludeLocation=false`。

登入後在設定頁核對區域、定位權限及單車是否降級。要發現新車時才使用「重新載入車輛」；這會對 Fleet API 送出計費的車輛清單操作。一般部署使用純 Fleet REST，不需開啟 `telemetry` profile。

目前官方遙測映像有待修補的高嚴重度通報。只做[遙測靜態檢查](fleet-telemetry/README.md)，不要啟用正式遙測或操作實車。更多設定見[繁中 Compose 部署指南](DOCKER-COMPOSE.zh-TW.md)。
