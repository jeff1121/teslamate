defmodule TeslaMate.HTTPTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias TeslaApi.Config

  setup do
    prior_config = Application.fetch_env!(:teslamate, Config)
    prior_proxy = System.get_env("NOMINATIM_PROXY")
    System.delete_env("NOMINATIM_PROXY")

    on_exit(fn ->
      Application.put_env(:teslamate, Config, prior_config)
      if prior_proxy, do: System.put_env("NOMINATIM_PROXY", prior_proxy)
      unless prior_proxy, do: System.delete_env("NOMINATIM_PROXY")
    end)
  end

  test "預設 API 與認證主機有各自的連線池" do
    configure_fleet(%{})
    pools = TeslaMate.HTTP.pools()

    assert pools["https://fleet-api.prd.na.vn.cloud.tesla.com"] == [size: 10]

    assert pools["https://fleet-auth.prd.vn.cloud.tesla.com"] == [
             protocols: [:http1, :http2],
             conn_opts: [transport_opts: [versions: [:"tlsv1.3"]]]
           ]
  end

  test "相同的覆寫主機保有 API 容量與認證 TLS 設定" do
    configure_fleet(%{
      "TESLA_API_HOST" => "https://fleet.example:443/",
      "TESLA_AUTH_HOST" => "https://fleet.example",
      "TESLA_API_POOL_SIZE" => "17"
    })

    assert TeslaMate.HTTP.pools()["https://fleet.example"] == [
             size: 17,
             protocols: [:http1, :http2],
             conn_opts: [transport_opts: [versions: [:"tlsv1.3"]]]
           ]
  end

  test "no env -> nominatim has only size: 3" do
    System.delete_env("NOMINATIM_PROXY")
    pools = TeslaMate.HTTP.pools()
    assert pools["https://nominatim.openstreetmap.org"] == [size: 3]
  end

  test "valid http proxy -> nominatim has conn_opts" do
    System.put_env("NOMINATIM_PROXY", "http://127.0.0.1:7890")
    pools = TeslaMate.HTTP.pools()

    assert pools["https://nominatim.openstreetmap.org"] ==
             [size: 3, conn_opts: [proxy: {:http, "127.0.0.1", 7890, []}]]
  end

  test "代理通訊協定無效時安全回退且不記錄帳密" do
    log =
      capture_log(fn ->
        System.put_env("NOMINATIM_PROXY", "socks5://user:proxy-password-marker@127.0.0.1:1080")
        pools = TeslaMate.HTTP.pools()
        assert pools["https://nominatim.openstreetmap.org"] == [size: 3]
      end)

    assert log =~ "unsupported scheme"
    assert log =~ "fallback: no proxy"
    refute log =~ "proxy-password-marker"
  end

  defp configure_fleet(env) do
    Application.put_env(:teslamate, Config, Config.load!(&Map.get(env, &1)))
  end
end
