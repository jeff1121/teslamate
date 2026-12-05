---
title: Docker install
sidebar_label: Docker
---

This document provides the necessary steps for installation of TeslaMate on any system that runs Docker. You run NixOS? We got you covered, see [NixOS install](nixos.md).

:::info
This setup is recommended only if you are running TeslaMate **on your home network**, as otherwise your Tesla API tokens might be at risk.
If you intend to access TeslaMate from the Internet, the recommended way is to use a secure connection (such as a VPN, Cloudflare Tunnel, Tailscale, Zero Tier and a reverse proxy for portless access) for secured access to your TeslaMate instance outside your home network.
Alternatively, you can use a reverse proxy (such as Traefik, Apache2 or Caddy) with appropriate hardening to secure your TeslaMate instance before exposing it to the internet, check out the [advanced guides with Traefik](../advanced_guides/traefik.md) for an example how to use Traefik with TeslaMate. Or you can use the [advanced guides with Apache](../advanced_guides/apache.md) to set up TeslaMate with Apache2, TLS and HTTP Basic Auth.
:::

## Requirements

- Docker _(if you are new to Docker, see [Installing Docker](https://docs.docker.com/engine/install/) and [Docker Compose](https://docs.docker.com/compose/install/linux/))_
- A Machine that's always on, so TeslaMate can continually fetch data
- At least 1 GB of RAM on the machine for the installation to succeed. It is recommended to have at least 2 GB of RAM for optimal operation.
- External internet access, to talk to tesla.com
- Docker images are available for aarch64 (ARM 64-bit) and amd64 (Intel/AMD 64-bit). For Raspberry Pi users: armv7 is no longer supported. You must use a 64-bit Raspberry Pi OS with an ARMv8-compatible board (Raspberry Pi 3 or newer)

## Instructions

1. Create a file called `docker-compose.yml` with the following content:

   ```yml title="docker-compose.yml"
   services:
     teslamate:
       image: "${TESLAMATE_IMAGE:?請指定已驗證的 TeslaMate 映像}"
       restart: always
       environment:
         - ENCRYPTION_KEY=secretkey #replace with a secure key to encrypt your Tesla API tokens
         - TESLA_FLEET_CLIENT_ID=${TESLA_FLEET_CLIENT_ID:-}
         - TESLA_FLEET_REGION=${TESLA_FLEET_REGION:-na}
         - DATABASE_USER=teslamate
         - DATABASE_PASS=password #insert your secure database password!
         - DATABASE_NAME=teslamate
         - DATABASE_HOST=database
         - MQTT_HOST=mosquitto
       ports:
         - 4000:4000
       volumes:
         - ./import:/opt/app/import
       cap_drop:
         - all

     database:
       image: postgres:19-trixie
       restart: always
       environment:
         - POSTGRES_USER=teslamate
         - POSTGRES_PASSWORD=password #insert your secure database password!
         - POSTGRES_DB=teslamate
       volumes:
         - teslamate-db:/var/lib/postgresql

     grafana:
       image: "${GRAFANA_IMAGE:?請指定已驗證的 Grafana 映像}"
       restart: always
       environment:
         - DATABASE_USER=teslamate
         - DATABASE_PASS=password #insert your secure database password!
         - DATABASE_NAME=teslamate
         - DATABASE_HOST=database
       ports:
         - 3000:3000
       volumes:
         - teslamate-grafana-data:/var/lib/grafana

     mosquitto:
       image: eclipse-mosquitto:2
       restart: always
       command: mosquitto -c /mosquitto-no-auth.conf
       # ports:
       #   - 1883:1883
       volumes:
         - mosquitto-conf:/mosquitto/config
         - mosquitto-data:/mosquitto/data

   volumes:
     teslamate-db:
     teslamate-grafana-data:
     mosquitto-conf:
     mosquitto-data:
   ```

2. 在 Compose 檔旁建立本機 `.env`，填入已為部署提交建置並通過成品掃描的映像。不要改用上游 `latest`。若要直接從儲存庫建置，請改用根目錄 `docker-compose.yml` 和 `QuickStart.md`，不要覆蓋原檔。

   ```plaintext title=".env"
   TESLAMATE_IMAGE=
   GRAFANA_IMAGE=
   TESLA_FLEET_CLIENT_ID=
   TESLA_FLEET_REGION=na
   ```

   要記錄車輛，先完成 [Fleet 應用程式、Partner 註冊與帳單設定](../configuration/api.md#tesla-fleet-api)，填入相符的 Client ID 和區域。只匯入舊資料時可不填 Client ID。不要在這份檔案放取權杖工具的 Client Secret、Access Token 或 Refresh Token，也不要將檔案提交到 Git。

3. 在 Compose 檔設定安全的 `ENCRYPTION_KEY`，並在 `DATABASE_PASS` 和 `POSTGRES_PASSWORD` 填入一致的強密碼。
4. 確認 Compose 組態，再啟動純 Fleet REST 部署。此範例不啟用 Fleet Telemetry：

   ```bash
   docker compose config --quiet
   docker compose up -d
   ```

## Usage

1. [取得同一應用程式核發的 Fleet 權杖](tokens.md)。
2. 在可信的區域網路開啟 TeslaMate，例如 [http://localhost:4000](http://localhost:4000)。
3. 將 Access Token 和 Refresh Token 貼到 TeslaMate 登入頁。
4. The Grafana dashboards are available at [http://your-ip-address:3000](http://localhost:3000). Log in with the default user `admin` (initial password `admin`) and enter a secure password.
5. In the TeslaMate web interface, go to _Settings → URLs_ and set the _Web App_ and _Dashboards_ URLs, so the links between TeslaMate and Grafana work in both directions.

## Update

To update the running TeslaMate configuration to the latest version, follow: [Upgrading to a new version](../upgrading.mdx)
