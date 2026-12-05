# 自架 Fleet Telemetry

> **目前不要啟用正式遙測。** 本專案釘選的官方 `v0.10.2` 映像在 amd64 與 arm64 都有高嚴重度 OpenSSL [CVE-2026-84782](https://security-tracker.debian.org/tracker/CVE-2026-84782)。待官方推出修補映像、核對摘要並重掃兩種架構後，才可進行啟動與實車操作。現階段只做靜態檢查並維持純 Fleet REST，不以未驗證映像代替。

未啟用 `telemetry` profile 時，Docker Compose 仍只有 TeslaMate、Grafana、PostgreSQL 與 Mosquitto，不需要本目錄的任何本機檔案。啟用遙測時，**必須同時套用 `compose.mqtt-acl.yml`**，它會啟用 Mosquitto 認證並掛上遙測伺服器的正式設定。只開 profile 雖能通過靜態檢查，但官方映像會因找不到組態而停止，不會把車輛資料送到預設的無認證 Mosquitto。

所有操作都從儲存庫根目錄執行。實際組態、帳密、憑證與私鑰請放在 `fleet-telemetry/local/` 或受保護的秘密管理位置。該目錄不納入 Git，整個遙測目錄也不送進 TeslaMate 映像建置情境。只有公鑰對外發布；不要把任何私鑰、權杖或帳密貼進日誌、工單或文件。

## 1. 註冊應用程式並配對虛擬金鑰

1. 在 Tesla Developer 建立 Fleet 應用程式。第一次設定才產生 NIST P-256（`prime256v1`）應用程式金鑰；已註冊的應用程式應沿用原金鑰，不要覆寫。

   ```sh
   umask 077
   mkdir -p fleet-telemetry/local/app
   openssl ecparam -name prime256v1 -genkey -noout -out fleet-telemetry/local/app/private-key.pem
   openssl ec -in fleet-telemetry/local/app/private-key.pem -pubout -out fleet-telemetry/local/app/public-key.pem
   ```

2. 在開發者網域的 `https://<developer-domain>/.well-known/appspecific/com.tesla.3p.public-key.pem` 代管 `public-key.pem`。用該應用程式的 [Partner Token](https://developer.tesla.com/docs/fleet-api/authentication/partner-tokens) 呼叫目標區域的 `POST /api/1/partner_accounts`，再以 `GET /api/1/partner_accounts/public_key?domain=<developer-domain>` 核對註冊的公鑰。
3. 車主在手機開啟 `https://tesla.com/_ak/<developer-domain>` 並配對。依 [Tesla 官方車輛前置條件](https://developer.tesla.com/docs/fleet-api/fleet-telemetry#vehicle-setup)，使用下述命令代理派發時，車輛韌體至少須為 `2024.26`；採用 Intel Atom 車機的 Model S／X 則至少須為 `2025.20`。確認車款支援遙測，不支援時繼續使用 Fleet REST 模式。

## 2. 設定伺服器及 MQTT 帳號

將 `config.example.json` 複製為 `fleet-telemetry/local/config.json`。將遙測服務的 TLS 憑證鏈與私鑰放在 `fleet-telemetry/local/tls/fullchain.pem` 與 `fleet-telemetry/local/tls/privkey.pem`。這一組是**遙測伺服器**的 TLS 憑證，不是前一節的應用程式金鑰；伺服器使用官方映像內建的 Tesla 正式環境 CA 驗證車輛憑證。正式環境不要改用測試 CA。

將 `mosquitto.example.conf`、`mosquitto.example.acl` 分別複製到 `fleet-telemetry/local/mosquitto/mosquitto.conf`、`fleet-telemetry/local/mosquitto/mosquitto.acl`。以 `mosquitto_passwd` 互動輸入不同的強密碼，不要把密碼放在指令參數。只有還沒有密碼檔時才執行第一行；`-c` 會覆寫既有檔案。

```sh
mosquitto_passwd -c fleet-telemetry/local/mosquitto/passwords fleet-telemetry
mosquitto_passwd fleet-telemetry/local/mosquitto/passwords teslamate-telemetry
mosquitto_passwd fleet-telemetry/local/mosquitto/passwords teslamate-publisher
```

| 帳號                  | 主題與權限                                       | 密碼放置位置                           |
| --------------------- | ------------------------------------------------ | -------------------------------------- |
| `fleet-telemetry`     | 只寫 `telemetry/#`                               | `local/config.json` 的 `mqtt.password` |
| `teslamate-telemetry` | 只讀 `telemetry/#`                               | `FLEET_TELEMETRY_MQTT_PASSWORD`        |
| `teslamate-publisher` | 只寫 `teslamate/#` 及 `homeassistant/#` 自動探索 | `MQTT_PASSWORD`                        |

後兩個環境變數可由本機秘密管理工具或不納入 Git 的 Compose 環境檔提供。啟用 TeslaMate 的遙測訂閱時，必須提供 `FLEET_TELEMETRY_MQTT_PASSWORD`。若不對外發布狀態，設定 `DISABLE_MQTT=true`，可以略過 `teslamate-publisher` 帳號及其密碼，不影響遙測訂閱。既有 Home Assistant 等訂閱者須改用另建的帳號及所需主題的唯讀 ACL，不共用上述帳號。

收緊本機設定及私鑰的權限，僅讓必要的容器使用者讀取。官方 Fleet Telemetry 映像以 UID `65532` 執行，官方 Mosquitto 映像的帳號 UID/GID 為 `1883`；請依主機及容器的 UID 映射調整檔案擁有者和目錄存取權限，不要為了使掛載可讀而開放秘密給所有使用者。Mosquitto 不發布 `1883` 到主機，內網 MQTT 帳密與資料未經 TLS 加密，請限制可加入 `teslamate` 網路的服務。

## 3. 靜態檢查與修補後的 mTLS 驗證

ACL 覆寫檔不會自行啟用 TeslaMate 訂閱，須明確設定 `FLEET_TELEMETRY_ENABLED=true`。驗證組態請保留 `--quiet`，不要輸出展開後的密碼。

```sh
FLEET_TELEMETRY_ENABLED=true docker compose -f docker-compose.yml \
  -f fleet-telemetry/compose.mqtt-acl.yml --profile telemetry config --quiet
```

**目前只執行上方靜態檢查。** 等官方修補映像、核對摘要且雙架構重新掃描通過後，才可執行下方啟動指令及後續操作。之後重新部署或更新容器時，也要帶入同一訂閱設定。

```sh
FLEET_TELEMETRY_ENABLED=true docker compose -f docker-compose.yml \
  -f fleet-telemetry/compose.mqtt-acl.yml --profile telemetry up -d
```

`fleet-telemetry` 加入 `public-web` 與 `teslamate`，在容器內監聽 `8443`，不綁定主機埠。請使用專用子網域，將外部 TCP `443` 依 SNI **原樣轉送**到 `fleet-telemetry:8443`。反向代理必須採用 **TCP／TLS Passthrough**，不可用一般 HTTPS 反向代理終止、重加密或改寫車輛的 TLS 連線；車輛與 Fleet Telemetry 必須直接完成雙向憑證驗證。

從外網用正確的伺服器 CA 鏈測試，確認收到預期憑證、主機名稱可驗證，且連線端點送出 `CertificateRequest`。未提供車輛憑證時遭拒是正常的。`CertificateRequest` 只表示連線端點要求用戶端憑證，不能證明 TCP 直通；仍須核對代理的 TCP／SNI 路由未終止 TLS，並以實車驗證握手和遙測資料都到達伺服器。

```sh
openssl s_client -connect telemetry.example.com:443 -servername telemetry.example.com \
  -verify_hostname telemetry.example.com -CAfile fleet-telemetry/local/telemetry-ca.pem \
  -verify_return_error -msg </dev/null
```

## 4. 派發車輛遙測組態

1. 複製 `vehicle-telemetry-fields.example.json` 至 `fleet-telemetry/local/` 後再填入真實 VIN、遙測網域、**外部**埠號及伺服器 CA 鏈的 PEM 文字（JSON 字串中的換行用 `\n`）。依 [Tesla 官方車輛設定文件](https://developer.tesla.com/docs/fleet-api/fleet-telemetry#configuring-a-vehicle)，`Location` 和 `GpsHeading` 需要 `vehicle_location`。若未授權該範圍或共享車輛禁止定位，移除這兩個欄位再派發。範本間隔是兩次變更傳送的最短時間，不是固定心跳；可依用量與精度調整。
2. 依[官方 Vehicle Command Proxy 指南](https://github.com/teslamotors/vehicle-command#installation-and-configuration)在受控主機啟動 `tesla-http-proxy`，用步驟 1 的應用程式私鑰簽章。管理用代理只綁本機，不是對外轉送車輛訊號的代理；代理的 HTTPS 憑證也與應用程式私鑰分開管理。

   ```sh
   tesla-http-proxy -host 127.0.0.1 -port 4443 \
     -tls-key /secure/proxy-key.pem -cert /secure/proxy-cert.pem \
     -key-file fleet-telemetry/local/app/private-key.pem
   ```

3. 信任管理用代理的 HTTPS 憑證後，使用同一應用程式核發的**使用者 Access Token** 作為 Bearer 權杖，將填好的 JSON 用 `Content-Type: application/json` 送至代理的 `POST /api/1/vehicles/fleet_telemetry_config`。派發前請核對 [官方端點](https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-endpoints#fleet-telemetry-config-create)及[官方授權範圍](https://developer.tesla.com/docs/fleet-api/authentication/overview#scopes)。公開端點文件未列出非定位派發所需的確切 OAuth scope；不要把上一步的定位權限當成通用派發權限。不要把 Partner Token、應用程式私鑰或 Client Secret 放進 TeslaMate 容器。
4. 檢查回應的 `skipped_vehicles`，並以 `GET /api/1/vehicles/{vin}/fleet_telemetry_config` 確認車輛回報 `synced: true`。註冊、配對、車輛韌體以及帳單保護皆應在實車上另行確認。

## MQTT 訊息契約

官方映像固定為 [v0.10.2](https://github.com/teslamotors/fleet-telemetry/releases/tag/v0.10.2) 與 Compose 中的多架構摘要。設定由官方 MQTT 派送器傳送解碼後的 JSON，不保留上一次訊息：

- `telemetry/<VIN>/v/<FieldName>`：每個訊號各有一則 JSON 值；型別可能依韌體而異。
- `telemetry/<VIN>/connectivity`：含 `ConnectionId`、`Status` 和 `CreatedAt` 的 JSON 物件，連線狀態為大寫 `CONNECTED`／`DISCONNECTED`。
- `telemetry/<VIN>/errors/<ErrorName>`：含 `Body`、`Tags` 和 `CreatedAt` 的 JSON 物件。

如需變更主題前綴，`config.json` 的 `mqtt.topic_base`、Compose 的 `FLEET_TELEMETRY_TOPIC_BASE` 與 Mosquitto ACL 必須一起更新。

參考：[Tesla Fleet Telemetry 安裝指南](https://github.com/teslamotors/fleet-telemetry/tree/v0.10.2)、[官方車輛訊號清單](https://developer.tesla.com/docs/fleet-api/fleet-telemetry/available-data)、[Fleet API 車輛端點](https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-endpoints#fleet-telemetry-config-create)。
