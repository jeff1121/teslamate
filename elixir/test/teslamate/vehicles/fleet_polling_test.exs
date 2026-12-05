defmodule TeslaMate.Vehicles.FleetPollingTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.Vehicles.Vehicle.Summary

  setup do
    key = "POLLING_ASLEEP_INTERVAL"
    old = System.get_env(key)
    System.delete_env(key)

    on_exit(fn ->
      if old, do: System.put_env(key, old), else: System.delete_env(key)
    end)
  end

  test "純 REST 模式不會在車輛剛休眠後做短間隔的狀態查詢", %{test: name} do
    :ok = start_asleep(name)
    refute_receive {ApiMock, {:get_vehicle, "1000"}}, 40
    assert_receive {ApiMock, {:get_vehicle, "1000"}}
  end

  test "可用小數秒覆寫休眠輪詢，不被預設值蓋過", %{test: name} do
    System.put_env("POLLING_ASLEEP_INTERVAL", "5.5")
    :ok = start_asleep(name)
    assert_receive {ApiMock, {:get_vehicle, "1000"}}, 80
  end

  test "無效的休眠輪詢設定會安全退回預設", %{test: name} do
    System.put_env("POLLING_ASLEEP_INTERVAL", "later")
    :ok = start_asleep(name)
    refute_receive {ApiMock, {:get_vehicle, "1000"}}, 40
    assert_receive {ApiMock, {:get_vehicle, "1000"}}
  end

  test "已啟用 Fleet Telemetry 的車輛採較長的休眠輪詢", %{test: name} do
    old = Application.fetch_env!(:teslamate, TeslaApi.Config)
    env = %{"FLEET_TELEMETRY_ENABLED" => "true", "MQTT_HOST" => "broker.example"}
    Application.put_env(:teslamate, TeslaApi.Config, TeslaApi.Config.load!(&Map.get(env, &1)))
    on_exit(fn -> Application.put_env(:teslamate, TeslaApi.Config, old) end)

    :ok = start_asleep(name, true)
    refute_receive {ApiMock, {:get_vehicle, "1000"}}, 170
    assert_receive {ApiMock, {:get_vehicle, "1000"}}
  end

  defp start_asleep(name, streaming? \\ false) do
    :ok =
      start_vehicle(name, [{:ok, %TeslaApi.Vehicle{state: "asleep"}}],
        observe_requests: true,
        settings: %{use_streaming_api: streaming?}
      )

    assert_receive {ApiMock, {:get_vehicle, "1000"}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}
    :ok
  end
end
