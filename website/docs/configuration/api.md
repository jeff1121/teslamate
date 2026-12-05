---
title: 設定官方 Tesla Fleet API 與遙測
---

這個版本使用**自己註冊的 Tesla 應用程式**和官方 Fleet API。一般部署只需 Fleet REST。Fleet Telemetry 是選用功能，需要額外的伺服器、車輛配對與安全檢查。

## Tesla Fleet API

1. 在 [Tesla Developer](https://developer.tesla.com/) 建立自己的 Fleet 應用程式。依 [Tesla 官方入門說明](https://developer.tesla.com/docs/fleet-api/getting-started/what-is-fleet-api) 對外提供應用程式**公鑰**（`/.well-known/appspecific/com.tesla.3p.public-key.pem`），並完成所用區域的 Partner 註冊。不要發布私鑰。
2. 確認帳單已啟用並設定可接受的用量上限。帳單、區域和 Partner 註冊是不同條件；取得權杖不表示已可讀取車輛資料。
3. 在 TeslaMate 的執行環境設定 `TESLA_FLEET_CLIENT_ID`（該應用程式的 Client ID）及 `TESLA_FLEET_REGION`。主要區域如下，請以帳號的 [Tesla 官方區域規則](https://developer.tesla.com/docs/fleet-api#endpoints-and-regional-requirements) 為準：

   | 設定         | 區域                       |
   | ------------ | -------------------------- |
   | `na`（預設） | 北美與亞太區，不含中國大陸 |
   | `eu`         | 歐洲、中東與非洲           |
   | `cn`         | 中國大陸                   |

   一般部署不要覆寫主機網址。如需進階組態，請參考[環境變數](./environment_variables.md)；不得將 Fleet 主機覆寫成第三方權杖代理。

4. 透過[本專案取權杖流程](../installation/tokens.md)取得同一應用程式核發的**使用者** Access Token 和 Refresh Token。貼入自己的 TeslaMate 登入頁。Client Secret 只提供給你自行執行的取權杖工具；TeslaMate 不需要它。登入時會先嘗試正式表單更新，再向 Tesla 核對區域，成功後加密保存最新權杖。
5. 確認設定頁顯示正確的權杖區域與 `vehicle_location` 狀態。重新載入車輛會送出一次清單操作，並只啟動未在記錄的新車，不中斷正在記錄的車。清單若有分頁，Fleet API 會有相應的分頁請求，請將它們納入用量考量。

### 不授予定位權限

使用 `TeslaOAuth__IncludeLocation=false` 取得未要求定位的權杖，仍可讀取授權的車況。若共享車輛隱藏定位，或該車的定位請求收到明確拒絕，TeslaMate 會對該車降級而不影響同帳號其他車輛。沒有可用座標就不寫位置、不查圍欄、地址或海拔。完全沒有合法起始位置時，現有資料庫無法新建需要位置的充電歷程；即時電量等車況仍可觀測，此限制不會清除原有歷史。

### 計費與錯誤提示

Fleet API 會依 Tesla 的方案與用量計費。設定頁的計數是自目前程序啟動以來的觀測，不是實際帳單；等候秒數是收到該次回應時的值，不是倒數。

| 回應  | 處理方式與排查方向                                                   |
| ----- | -------------------------------------------------------------------- |
| `402` | 進入較長退避；確認付款方式與使用上限。                               |
| `403` | 明確定位拒絕會對該車改用無定位查詢；其他權限拒絕會退避，應檢查授權。 |
| `412` | 退避並等待操作者在正確區域完成 Partner 註冊。                        |
| `421` | 退避；核對帳號的區域和 `TESLA_FLEET_REGION`。                        |
| `429` | 尊重伺服器提供的等候提示；缺少可辨識提示時等待 300 秒。              |

純 REST 預設行駛每 15 秒、充電每 30 秒、在線待機每 60 秒、休眠每 120 秒；這是輪詢設定，不代表每台車的訊號更新頻率。長時間退避時不要反覆按重新載入或重啟容器逼迫重送請求。

## Fleet Telemetry（選用）

> **目前不要啟用正式遙測。** 本專案釘選的官方 `v0.10.2` 映像在 `linux/amd64` 與 `linux/arm64` 皆有高嚴重度 OpenSSL 通報 [CVE-2026-84782](https://security-tracker.debian.org/tracker/CVE-2026-84782)。待官方推出修補映像、重新核對版本／摘要並完成雙架構掃描後，才可開啟遙測。在此之前維持純 Fleet REST，不替換成未驗證的映像。

修補條件滿足後，依部署 checkout 的 `fleet-telemetry/README.md` 準備公開遙測網域、正式 TLS 憑證、Partner 註冊與虛擬金鑰配對。對外的 TCP 443 必須用 **TLS Passthrough** 轉至遙測伺服器，讓車輛直接完成雙向 TLS；一般 HTTPS 終止代理不能代替它。車輛指令代理若用於派發設定，應限於官方工具與維護網路，不是 TeslaMate 的 Fleet API 或遙測代理。

Compose 必須同時套用 `fleet-telemetry/compose.mqtt-acl.yml`、開啟 `telemetry` profile，並明確設定 `FLEET_TELEMETRY_ENABLED=true`。遙測發布、遙測訂閱及 TeslaMate 狀態發布使用不同 MQTT 帳號；Mosquitto 不發布主機埠。`DISABLE_MQTT=true` 只停用 TeslaMate 對外狀態發布，不關閉內部遙測訂閱。設定頁顯示 broker 是否已連線，這不表示任何車輛已送出訊號。

行駛或充電期間確實收到有效遙測時，REST 詳情預設拉長至每 60 秒，用來補齊非串流欄位；靜默或斷線仍可退回 REST，並保留計費退避。已啟用遙測訂閱、該車已勾選串流且 broker 已連線時，休眠狀態查詢預設拉長至每 300 秒。Fleet Telemetry 未提供的海拔在合法座標可取得地形資料時由 SRTM 補齊。

## 自舊部署升級

備份資料庫並保留原來的加密金鑰、資料卷與 Compose 專案名稱。移除舊的代理環境鍵及舊串流主機設定；先用官方 Fleet 流程取得新權杖。若舊部署仍設定 `TESLA_AUTH_CLIENT_ID`，應換成 `TESLA_FLEET_CLIENT_ID`。舊權杖不能當成官方 Fleet 權杖繼續使用。既有單車串流選項會保留，但全域遙測關閉時不會開啟訂閱。
