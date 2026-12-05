defmodule TeslaMate.FleetTelemetry.SupervisorTest do
  use ExUnit.Case, async: false

  import Mock

  alias TeslaApi.Config
  alias TeslaApi.Stream.Data
  alias TeslaMate.{Api, FleetTelemetry}
  alias TeslaMate.Auth.Tokens
  alias TeslaMate.FleetTelemetry.{MqttHandler, Session}

  defmodule ConnectionStub do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    def connection(status), do: GenServer.call(__MODULE__, {:connection, status})
    def subscriptions, do: GenServer.call(__MODULE__, :subscriptions)

    @impl true
    def init(opts) do
      {handler, args} = Keyword.fetch!(opts, :handler)
      {:ok, state} = handler.init(args)
      {:ok, state} = handler.connection(:up, state)
      {:ok, {handler, state, Keyword.fetch!(opts, :subscriptions)}}
    end

    @impl true
    def handle_call({:connection, status}, _from, {handler, state, subscriptions}) do
      {:ok, state} = handler.connection(status, state)
      {:reply, :ok, {handler, state, subscriptions}}
    end

    def handle_call(:subscriptions, _from, {_handler, _state, subscriptions} = state),
      do: {:reply, subscriptions, state}
  end

  setup tags do
    previous = for key <- [Config, :mqtt], do: {key, Application.fetch_env(:teslamate, key)}

    env = %{
      "FLEET_TELEMETRY_ENABLED" => "true",
      "FLEET_TELEMETRY_MQTT_HOST" => "broker.example.invalid",
      "FLEET_TELEMETRY_TOPIC_BASE" => Map.get(tags, :topic_base, "telemetry"),
      "TESLA_FLEET_CLIENT_ID" => "synthetic-id"
    }

    Application.put_env(:teslamate, Config, Config.load!(&Map.get(env, &1)))
    # 執行期在 DISABLE_MQTT=true 時傳入 nil，不需啟動對外發布程序。
    Application.put_env(:teslamate, :mqtt, nil)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:teslamate, key, value)
        {key, :error} -> Application.delete_env(:teslamate, key)
      end)
    end)

    start_supervised!({FleetTelemetry, connection: ConnectionStub})
    :ok
  end

  test "停用對外 MQTT 發布時，內部遙測仍可接收訊號" do
    assert FleetTelemetry.enabled?()
    TestHelper.eventually(fn -> assert FleetTelemetry.connected?() end)

    owner = self()
    vin = "TEST-VIN-SUPERVISOR"
    assert {:ok, _pid} = Session.start_link(vin: vin, receiver: &send(owner, &1), window_ms: 5)
    publish(vin, "VehicleSpeed", "42")
    assert_receive %Data{speed: 42}
  end

  @tag topic_base: "/garage/telemetry"
  test "訂閱與派送使用完全相同的主題前綴，斷線時更新訂閱端狀態" do
    TestHelper.eventually(fn -> assert FleetTelemetry.connected?() end)

    assert [
             {"/garage/telemetry/+/v/+", 1},
             {"/garage/telemetry/+/connectivity", 1},
             {"/garage/telemetry/+/errors/+", 1}
           ] = ConnectionStub.subscriptions()

    owner = self()
    vin = "TEST-VIN-GARAGE"
    assert {:ok, _pid} = Session.start_link(vin: vin, receiver: &send(owner, &1), window_ms: 5)
    assert {:ok, state} = MqttHandler.init(topic_base: "/garage/telemetry")

    assert {:ok, ^state} =
             MqttHandler.handle_message(["", "garage", "telemetry", vin, "v", "Soc"], "73", state)

    assert_receive %Data{soc: 73}

    assert :ok = ConnectionStub.connection(:down)
    refute FleetTelemetry.connected?()
    assert :ok = ConnectionStub.connection(:up)
    assert FleetTelemetry.connected?()
    assert :ok = ConnectionStub.connection(:terminated)
    refute FleetTelemetry.connected?()
  end

  test "遙測只透過已登入的 VIN 接收；無定位權限仍可收到其他觀測" do
    {:ok, _} = Application.ensure_all_started(:fuse)
    start_supervised!({AuthMock, name: :telemetry_auth, tokens: nil, pid: self()})
    start_supervised!({VehiclesMock, name: :telemetry_vehicles, pid: self()})

    start_supervised!(
      {Api,
       name: :telemetry_api,
       auth: {AuthMock, :telemetry_auth},
       vehicles: {VehiclesMock, :telemetry_vehicles}}
    )

    owner = self()
    vin = "TEST-VIN-NO-LOCATION"
    receiver = &send(owner, &1)
    assert {:error, :not_signed_in} = Api.stream(:telemetry_api, vin, receiver)

    access = FleetJWT.build()

    with_mock Tesla.Adapter.Finch,
      call: fn env, _opts ->
        body =
          case {env.method, URI.parse(env.url).path} do
            {:post, "/oauth2/v3/token"} ->
              %{
                "access_token" => access,
                "refresh_token" => "synthetic-rotated",
                "expires_in" => 28_800
              }

            {:get, "/api/1/users/region"} ->
              %{"response" => %{"region" => "na", "fleet_api_base_url" => FleetJWT.na()}}
          end

        {:ok, %{env | status: 200, body: body}}
      end do
      assert :ok =
               Api.sign_in(:telemetry_api, %Tokens{access: access, refresh: "synthetic-refresh"})

      stop_supervised!(FleetTelemetry)
      assert {:error, :telemetry_unavailable} = Api.stream(:telemetry_api, vin, receiver)
      publish(vin, "VehicleSpeed", "17")
      start_supervised!({FleetTelemetry, connection: ConnectionStub})

      assert {:ok, pid} = Api.stream(:telemetry_api, vin, receiver)
      assert {:error, {:already_started, ^pid}} = Api.stream(:telemetry_api, vin, receiver)

      publish(vin, "Location", ~s({"latitude":25.04,"longitude":121.56}))
      publish(vin, "GpsHeading", "180")
      publish(vin, "VehicleSpeed", "42")

      assert_receive %Data{
                       speed: 42,
                       est_lat: nil,
                       est_lng: nil,
                       elevation: nil,
                       heading: nil,
                       est_heading: nil
                     } = frame

      assert Data.observed?(frame, :speed)
      refute Data.observed?(frame, :est_lat)
      refute Data.observed?(frame, :est_lng)
      refute Data.observed?(frame, :heading)
      refute Data.observed?(frame, :est_heading)

      assert :ok = Api.sign_out(:telemetry_api)
      assert {:error, :not_signed_in} = Api.stream(:telemetry_api, vin, receiver)
      publish(vin, "VehicleSpeed", "43")
      refute_receive %Data{speed: 43}, 400
    end
  end

  defp publish(vin, field, value) do
    assert {:ok, state} = MqttHandler.init(topic_base: "telemetry")

    assert {:ok, ^state} =
             MqttHandler.handle_message(["telemetry", vin, "v", field], value, state)
  end
end
