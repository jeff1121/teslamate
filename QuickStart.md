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

上表三項都必須設定，不能留空。`POSTGRES_IMAGE` 和 `MOSQUITTO_IMAGE` 未設定或留空時，Compose 會採用對應的公開映像。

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

### 預設：透過反向代理

根目錄的 Compose 不發布主機連接埠。讓反向代理容器加入 `public-web`，設定 HTTPS、存取驗證及以下轉發目標：

| 服務      | 反向代理轉發到          |
| --------- | ----------------------- |
| TeslaMate | `http://teslamate:4000` |
| Grafana   | `http://grafana:3000`   |

Grafana 已停用匿名存取。新部署請用設定的管理員帳號（預設 `admin`）和 `GRAFANA_PW` 登入；既有資料卷則使用原帳密。

### 選用：直接使用主機連接埠

若想從可信的區域網路直接開啟網頁，在根目錄新增本機覆寫檔 `docker-compose.ports.yml`。不用修改原 Compose，也不要提交此本機設定：

```yaml
services:
  teslamate:
    ports:
      - "4000:4000"
  grafana:
    ports:
      - "3000:3000"
```

這兩個對應未指定綁定 IP，會發布在所有主機網路介面。先以防火牆限制來源，再套用覆寫檔；不要把明文 HTTP 連接埠直接開放到公網。

```sh
docker compose -f docker-compose.yml -f docker-compose.ports.yml config --quiet
docker compose -f docker-compose.yml -f docker-compose.ports.yml up -d
```

套用後可用 `http://主機IP:4000` 開啟 TeslaMate、`http://主機IP:3000` 開啟 Grafana。覆寫檔不會取消 `public-web` 的前置需求，也不會發布 PostgreSQL 或 MQTT 的連接埠。

更多設定與限制請見[繁中 Compose 部署指南](DOCKER-COMPOSE.zh-TW.md)。
