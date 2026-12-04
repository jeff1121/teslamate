# Tesla-oauth 自管權杖工具

單一 ASP.NET Core Razor Pages Web App，使用**自己註冊的 Tesla Fleet 應用程式**取得 Access Token 與 Refresh Token。Tesla 授權完成後，同一個瀏覽器會自動回到結果頁並顯示兩個權杖。不需要桌面 App 或外部取權杖服務；Tesla 仍是權杖的發行方。此工具不是 Tesla 官方應用程式，也不支援 Owners API 取權杖、後續更新權杖或車輛指令。

## 使用前準備

1. 在 [Tesla Developer](https://developer.tesla.com/) 註冊你自己的 Fleet 應用程式，依 [Tesla 授權文件](https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens) 登錄完整的 HTTPS 回呼網址，例如 `https://oauth.example.com/oauth/callback`。請用你管理的真實網域，並讓設定與登錄網址完全一致。本工具一律請求 `openid`、`offline_access` 和 `vehicle_device_data`，預設也請求 `vehicle_location`；不請求車輛指令或充電控制權限。
2. 準備有有效憑證的自管 HTTPS 反向代理。代理須與後端在同一主機、能連到 `127.0.0.1:8765`，保留原始 Host 並**覆寫** `X-Forwarded-Proto` 為實際外部協定。Web App 只信任本機代理的一跳，不接受直接 HTTP 或不符合回呼設定的主機名。不要公開後端的 HTTP 埠。
3. 不要在代理記錄回呼查詢字串、授權標頭、表單或回應本文；不要快取結果頁。這是單操作者、單程序工具，不應部署為公開、多使用者的權杖服務。正式部署請使用仍在更新的 .NET 10 安全修補版。

## 設定與啟動

由可信的執行環境注入 [`.env.example`](.env.example) 列出的變數，ASP.NET Core 不會自動載入此檔。不要使用現有 TeslaMate 的 `.env`，也不要提交秘密。

| 設定                                               | 用途                                                                                                      |
| -------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| `TeslaOAuth__ClientId`／`TeslaOAuth__ClientSecret` | 你在 Tesla 註冊的應用程式。Client Secret 只放服務端。                                                     |
| `TeslaOAuth__RedirectUri`                          | 已登錄的 HTTPS 回呼，路徑為 `/oauth/callback`。                                                           |
| `TeslaOAuth__Region`                               | `na`（北美／亞太，含台灣，預設）或 `eu`（歐洲、中東與非洲）。                                             |
| `TeslaOAuth__IncludeLocation`                      | 省略時才預設為 `true`；明列時請用 `true` 或 `false`，不可留空。設為 `false` 時不請求 `vehicle_location`。 |
| `TeslaOAuth__OperatorKey`                          | 你自己產生的獨立隨機金鑰，可用 `openssl rand -hex 32` 產生。                                              |
| `TeslaOAuth__ListenPort`                           | 只在本機監聽的連接埠，預設 `8765`。                                                                       |

本工具目前不支援 `cn`：中國區需另行使用中國開發者帳號註冊並透過 `auth.tesla.cn` 授權。

從儲存庫根目錄執行：

```sh
dotnet run --project Tesla-oauth/web/TeslaOAuth.Web.csproj --no-launch-profile
```

以已設定的 HTTPS 網址開啟首頁，填入 **操作者金鑰**，不是 Tesla 密碼或 Client Secret。按「前往 Tesla 官方授權」後，只在 Tesla 官方頁面輸入 Tesla 帳密及 MFA。換碼時會檢查 Tesla 實際核准的範圍：至少要有 `vehicle_device_data`，啟用定位時還需要 `vehicle_location`。

若換碼回應的 `scope` 不存在或為 `null`，才依 [Tesla 官方建議](https://developer.tesla.com/docs/fleet-api/support/faq)讀取該回應核發的 Access Token 內的 JWT `scp`；無法確認必要權限時，會拒絕完成授權，不顯示權杖。若 `scope` 有明確值，就必須是包含必要權限的字串，否則無論 `scp` 為何都會拒絕。

完成後回到一次性結果頁，可核對目前設定的區域與換碼請求的 Audience。這兩項是請求設定，不代表已驗證權杖的 `aud`；已核准的權限範圍則來自 Tesla 的回應。也可核對 Access Token 效期（秒），再分別複製 Access Token 和 Refresh Token。結果頁網址不含權杖查詢參數，重新整理不會再次顯示；畫面及剪貼簿仍可能留有資料，用完請關頁並自行清除剪貼簿。

## 交給 TeslaMate 的限制

Owners API 與 Fleet 權杖不互通。請只在已支援[官方 Fleet API](../website/docs/configuration/api.md#tesla-fleet-api) 的目標 TeslaMate 貼入兩個權杖，並設定**同一個 Client ID** 與結果頁顯示的區域。Client Secret 不必提供給 TeslaMate。如要讀取真實車輛資料，也須先完成 Tesla 的 [Partner 註冊](https://developer.tesla.com/docs/fleet-api/getting-started/what-is-fleet-api)。不要把兩個權杖寫進 `.env`，也不要把它們當作第三方代理的 `TOKEN`。

貼上前，請確認目標 TeslaMate 版本支援依 [Fleet API 官方文件](https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens)以表單更新權杖：送出 `grant_type=refresh_token`、`client_id` 和 `refresh_token`，不傳 `scope` 或 `client_secret`。只支援舊版 JSON 請求的 TeslaMate 不符合此流程。請用自己的 Fleet 註冊環境實測登入後能否更新權杖及讀取所需的車輛資料；本工具的模擬測試不能證明實機相容。本工具不會使用 TeslaMate 正在使用的 Refresh Token 另行換發權杖。

## 本機驗證

```sh
dotnet build Tesla-oauth/web/TeslaOAuth.Web.csproj
dotnet test Tesla-oauth/tests/TeslaOAuth.Tests.csproj
```

測試使用假權杖與記憶體內的 ASP.NET Core 測試主機，不連真實 Tesla、不啟動現有車輛服務。
