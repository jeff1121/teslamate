defmodule TeslaApi.ConfigTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias TeslaApi.Config

  test "未設定區域時使用北美 Fleet 主機，不補入 Client ID" do
    config = load(%{})

    assert config.region == "na"
    assert config.api_host == "https://fleet-api.prd.na.vn.cloud.tesla.com"
    assert config.auth_host == "https://fleet-auth.prd.vn.cloud.tesla.com"
    assert config.auth_path == "/oauth2/v3"
    assert config.client_id == nil
  end

  test "歐洲與中國使用各自的 Fleet 主機" do
    assert %{
             api_host: "https://fleet-api.prd.eu.vn.cloud.tesla.com",
             auth_host: "https://fleet-auth.prd.vn.cloud.tesla.com"
           } =
             load(%{"TESLA_FLEET_REGION" => "eu"})

    assert %{
             api_host: "https://fleet-api.prd.cn.vn.cloud.tesla.cn",
             auth_host: "https://auth.tesla.cn"
           } =
             load(%{"TESLA_FLEET_REGION" => "cn"})
  end

  test "優先使用顯式主機與權杖路徑設定" do
    config =
      load(%{
        "TESLA_FLEET_REGION" => "eu",
        "TESLA_API_HOST" => "http://api.example:1234/",
        "TESLA_AUTH_HOST" => "https://auth.example",
        "TESLA_AUTH_PATH" => "/test/oauth/"
      })

    assert config.api_host == "http://api.example:1234"
    assert config.auth_host == "https://auth.example"
    assert config.auth_path == "/test/oauth"
  end

  test "拒絕無效區域或含帳密的主機，錯誤不帶入設定值" do
    invalid_settings = [
      {"TESLA_FLEET_REGION", "invalid-region-marker"},
      {"TESLA_AUTH_HOST", "https://user:invalid-origin-marker@auth.example"},
      {"TESLA_AUTH_PATH", "//invalid-path-marker.example/oauth"}
    ]

    for {name, value} <- invalid_settings do
      error = assert_raise ArgumentError, fn -> load(%{name => value}) end
      assert Exception.message(error) =~ name
      refute Exception.message(error) =~ "marker"
    end
  end

  test "新 Client ID 優先，僅使用舊名時警示且不記錄值" do
    assert load(%{
             "TESLA_FLEET_CLIENT_ID" => "fleet-client",
             "TESLA_AUTH_CLIENT_ID" => "legacy-client"
           }).client_id == "fleet-client"

    log =
      capture_log(fn ->
        assert load(%{"TESLA_AUTH_CLIENT_ID" => "legacy-client"}).client_id == "legacy-client"
      end)

    assert log =~ "TESLA_AUTH_CLIENT_ID"
    assert log =~ "TESLA_FLEET_CLIENT_ID"
    refute log =~ "legacy-client"
  end

  test "僅記錄 TOKEN 不再受支援的警示" do
    log = capture_log(fn -> load(%{"TOKEN" => "old-proxy-marker"}) end)

    assert log =~ "TOKEN"
    assert log =~ "不再受支援"
    refute log =~ "old-proxy-marker"
  end

  test "空白的 TOKEN 不輸出棄用警示" do
    for value <- ["", "  "] do
      refute capture_log(fn -> load(%{"TOKEN" => value}) end) =~ "TOKEN"
    end
  end

  test "停用對外發布不影響遙測沿用 MQTT_HOST" do
    config =
      load(%{
        "FLEET_TELEMETRY_ENABLED" => "true",
        "DISABLE_MQTT" => "true",
        "MQTT_HOST" => "mosquitto"
      })

    assert %{enabled: true, host: "mosquitto"} = config.telemetry
  end

  test "預設關閉遙測且沿用 MQTT 主機，不沿用一般 MQTT 帳密" do
    config = load(%{"MQTT_HOST" => "mosquitto", "MQTT_PASSWORD" => "general-mqtt-marker"})

    assert %{
             enabled: false,
             host: "mosquitto",
             port: 1883,
             tls: false,
             username: nil,
             password: nil,
             topic_base: "telemetry"
           } = config.telemetry
  end

  test "遙測可獨立設定 TLS、主機、帳密、埠與主題" do
    env = %{
      "FLEET_TELEMETRY_ENABLED" => "true",
      "FLEET_TELEMETRY_MQTT_HOST" => "telemetry.example",
      "FLEET_TELEMETRY_MQTT_USERNAME" => "telemetry-user",
      "FLEET_TELEMETRY_MQTT_PASSWORD" => "telemetry-password-marker",
      "FLEET_TELEMETRY_MQTT_TLS" => "true",
      "FLEET_TELEMETRY_TOPIC_BASE" => "local/telemetry",
      "MQTT_HOST" => "mosquitto",
      "DISABLE_MQTT" => "true"
    }

    telemetry = load(env).telemetry

    assert %{
             enabled: true,
             host: "telemetry.example",
             port: 8883,
             tls: true,
             username: "telemetry-user",
             password: "telemetry-password-marker",
             topic_base: "local/telemetry"
           } = telemetry

    refute inspect(telemetry) =~ "telemetry-password-marker"
    assert load(Map.put(env, "FLEET_TELEMETRY_MQTT_PORT", "4000")).telemetry.port == 4000
  end

  test "遙測組態錯誤不包含無效值" do
    error =
      assert_raise ArgumentError, fn ->
        load(%{"FLEET_TELEMETRY_MQTT_PORT" => "invalid-port-marker"})
      end

    assert Exception.message(error) =~ "FLEET_TELEMETRY_MQTT_PORT"
    refute Exception.message(error) =~ "invalid-port-marker"
  end

  defp load(env), do: Config.load!(&Map.get(env, &1))
end
