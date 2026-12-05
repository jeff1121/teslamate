---
title: 取得自管 Fleet 權杖
---

TeslaMate 需要同一個官方 Fleet 應用程式核發的**使用者 Access Token 與 Refresh Token**。本專案隨附的 `Tesla-oauth` 工具在你自己的環境執行；Tesla 是權杖核發方，不需要把 Tesla 密碼或權杖交給第三方服務。

1. 先完成 [Fleet API 的應用程式與區域設定](../configuration/api.md#tesla-fleet-api)。使用 `Tesla-oauth/README.md` 與該目錄的 `.env.example`，在可信的服務端環境注入 `TeslaOAuth__ClientId`、`TeslaOAuth__ClientSecret`、`TeslaOAuth__RedirectUri`、區域 `TeslaOAuth__Region` 和獨立隨機的 `TeslaOAuth__OperatorKey`。不要將它們貼進執行指令、日誌或工單。Client Secret 只供這個取權杖工具使用，不放入 TeslaMate 容器。
2. 設定與應用程式註冊相同的 HTTPS 回呼位址。此工具支援 `na` 和 `eu`；`cn` 請依 [Tesla 目前的官方使用者授權流程](https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens) 取得相符的 Fleet 權杖。
3. 透過自己的取權杖工具進入 Tesla 的授權頁；預設包含 `vehicle_location`。若不希望記錄定位，先把 `TeslaOAuth__IncludeLocation` 設為 `false` 再授權。
4. 回到工具的一次性結果頁時，核對**請求**區域／Audience、實際核准的權限和效期。複製兩組權杖後，直接貼入自己的 TeslaMate 登入頁，不要交給任何外部端點。結果頁只顯示一次；不要分享結果頁網址、截圖或權杖。
5. TeslaMate 的 `TESLA_FLEET_CLIENT_ID` 與 `TESLA_FLEET_REGION` 必須相符。登入會先更新權杖並核對帳號區域，再加密儲存；不要把 Access Token 或 Refresh Token 寫進 `.env`。首次成功後由 TeslaMate 自動更新，不需要定期再貼一次。

若畫面提示缺少必要權限，請核對是否核准 `vehicle_device_data`。如要啟用定位，另須取得 `vehicle_location`。Partner 註冊、區域或帳單問題可依 [Fleet API 設定指南](../configuration/api.md) 排查。
