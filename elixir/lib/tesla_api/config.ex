defmodule TeslaApi.Config do
  @moduledoc "集中讀取 Fleet API 與 Fleet Telemetry 的執行期組態。"

  require Logger

  defmodule Telemetry do
    @moduledoc false
    @derive {Inspect, except: [:username, :password]}
    defstruct [:enabled, :host, :port, :tls, :username, :password, :topic_base]
  end

  @derive {Inspect, except: [:client_id]}
  defstruct [:region, :client_id, :api_host, :auth_host, :auth_path, :api_pool_size, :telemetry]

  @fleet_auth "https://fleet-auth.prd.vn.cloud.tesla.com"
  @hosts %{
    "na" => {"https://fleet-api.prd.na.vn.cloud.tesla.com", @fleet_auth},
    "eu" => {"https://fleet-api.prd.eu.vn.cloud.tesla.com", @fleet_auth},
    "cn" => {"https://fleet-api.prd.cn.vn.cloud.tesla.cn", "https://auth.tesla.cn"}
  }

  def load!(get_env \\ &System.get_env/1) do
    region = setting(get_env, "TESLA_FLEET_REGION") || "na"

    {api_host, auth_host} =
      case Map.fetch(@hosts, region) do
        {:ok, hosts} -> hosts
        :error -> raise ArgumentError, "TESLA_FLEET_REGION 必須是 na、eu 或 cn。"
      end

    if setting(get_env, "TOKEN") do
      Logger.warning("TOKEN 已不再受支援，系統會忽略此設定。")
    end

    %__MODULE__{
      region: region,
      client_id: setting(get_env, "TESLA_FLEET_CLIENT_ID") || deprecated_client_id(get_env),
      api_host: origin!(get_env, "TESLA_API_HOST", api_host),
      auth_host: origin!(get_env, "TESLA_AUTH_HOST", auth_host),
      auth_path: auth_path!(get_env),
      api_pool_size: positive_integer!(get_env, "TESLA_API_POOL_SIZE", 10),
      telemetry: telemetry!(get_env)
    }
  end

  def region, do: current().region
  def client_id, do: current().client_id
  def api_host, do: current().api_host
  def auth_host, do: current().auth_host
  def auth_path, do: current().auth_path
  def api_pool_size, do: current().api_pool_size
  def telemetry, do: current().telemetry

  defp current, do: Application.fetch_env!(:teslamate, __MODULE__)

  defp origin!(get_env, key, default) do
    case URI.new(setting(get_env, key) || default) do
      {:ok,
       %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
           uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65_535 and
             uri.path in [nil, "", "/"] ->
        URI.to_string(%URI{uri | host: String.downcase(host), path: nil})

      _ ->
        raise ArgumentError, "#{key} 必須是 HTTP(S) 主機網址，不得包含帳密、路徑、查詢參數或片段。"
    end
  end

  defp auth_path!(get_env) do
    case URI.new(setting(get_env, "TESLA_AUTH_PATH") || "/oauth2/v3") do
      {:ok, %URI{scheme: nil, host: nil, path: "/" <> _ = path, query: nil, fragment: nil}} ->
        String.trim_trailing(path, "/")

      _ ->
        raise ArgumentError, "TESLA_AUTH_PATH 必須是以 / 開頭的路徑，不得包含主機、查詢參數或片段。"
    end
  end

  defp telemetry!(get_env) do
    enabled = boolean!(get_env, "FLEET_TELEMETRY_ENABLED")
    tls = boolean!(get_env, "FLEET_TELEMETRY_MQTT_TLS")
    host = setting(get_env, "FLEET_TELEMETRY_MQTT_HOST") || setting(get_env, "MQTT_HOST")
    topic_base = setting(get_env, "FLEET_TELEMETRY_TOPIC_BASE") || "telemetry"

    if enabled and is_nil(host) do
      raise ArgumentError, "啟用遙測時必須設定 FLEET_TELEMETRY_MQTT_HOST 或 MQTT_HOST。"
    end

    if String.contains?(topic_base, ["+", "#", <<0>>]) do
      raise ArgumentError, "FLEET_TELEMETRY_TOPIC_BASE 不得包含萬用字元或空字元。"
    end

    port = positive_integer!(get_env, "FLEET_TELEMETRY_MQTT_PORT", if(tls, do: 8883, else: 1883))

    if port > 65_535 do
      raise ArgumentError, "FLEET_TELEMETRY_MQTT_PORT 不得超過 65535。"
    end

    password = get_env.("FLEET_TELEMETRY_MQTT_PASSWORD")

    %Telemetry{
      enabled: enabled,
      host: host,
      port: port,
      tls: tls,
      username: setting(get_env, "FLEET_TELEMETRY_MQTT_USERNAME"),
      password: if(password == "", do: nil, else: password),
      topic_base: topic_base
    }
  end

  defp boolean!(get_env, key) do
    case setting(get_env, key) do
      nil -> false
      "false" -> false
      "true" -> true
      _ -> raise ArgumentError, "#{key} 必須為 true 或 false。"
    end
  end

  defp positive_integer!(get_env, key, default) do
    case setting(get_env, key) do
      nil ->
        default

      value ->
        case Integer.parse(value) do
          {integer, ""} when integer > 0 -> integer
          _ -> raise ArgumentError, "#{key} 必須為正整數。"
        end
    end
  end

  defp deprecated_client_id(get_env) do
    client_id = setting(get_env, "TESLA_AUTH_CLIENT_ID")

    if client_id do
      Logger.warning("TESLA_AUTH_CLIENT_ID 已棄用，請改用 TESLA_FLEET_CLIENT_ID。")
    end

    client_id
  end

  defp setting(get_env, key) do
    case String.trim(get_env.(key) || "") do
      "" -> nil
      value -> value
    end
  end
end
