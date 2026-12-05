defmodule TeslaMate.FleetTelemetry.SupervisorTest do
  use ExUnit.Case, async: false

  alias TeslaApi.Config
  alias TeslaMate.FleetTelemetry
  alias TeslaMate.FleetTelemetry.{MqttHandler, Session}

  defmodule ConnectionStub do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {handler, args} = Keyword.fetch!(opts, :handler)
      {:ok, state} = handler.init(args)
      {:ok, state} = handler.connection(:up, state)
      {:ok, state}
    end
  end

  test "停用對外 MQTT 發布時，內部遙測仍可接收訊號" do
    old_config = Application.fetch_env!(:teslamate, Config)
    old_mqtt = Application.get_env(:teslamate, :mqtt)

    config =
      Config.load!(
        &Map.get(
          %{
            "FLEET_TELEMETRY_ENABLED" => "true",
            "FLEET_TELEMETRY_MQTT_HOST" => "broker.example.invalid"
          },
          &1
        )
      )

    Application.put_env(:teslamate, Config, config)
    # 執行期在 DISABLE_MQTT=true 時傳入 nil，不需啟動對外發布程序。
    Application.put_env(:teslamate, :mqtt, nil)

    on_exit(fn ->
      Application.put_env(:teslamate, Config, old_config)

      if old_mqtt,
        do: Application.put_env(:teslamate, :mqtt, old_mqtt),
        else: Application.delete_env(:teslamate, :mqtt)
    end)

    start_supervised!({FleetTelemetry, connection: ConnectionStub})
    assert FleetTelemetry.enabled?()
    TestHelper.eventually(fn -> assert FleetTelemetry.connected?() end)

    owner = self()
    vin = "TEST-VIN-SUPERVISOR"
    assert {:ok, _pid} = Session.start_link(vin: vin, receiver: &send(owner, &1), window_ms: 5)
    assert {:ok, state} = MqttHandler.init(topic_base: "telemetry")

    assert {:ok, ^state} =
             MqttHandler.handle_message(["telemetry", vin, "v", "VehicleSpeed"], "42", state)

    assert_receive %TeslaApi.Stream.Data{speed: 42}
  end
end
