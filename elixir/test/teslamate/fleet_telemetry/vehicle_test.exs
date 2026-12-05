defmodule TeslaMate.FleetTelemetry.VehicleTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.{Log, Repo}
  alias TeslaMate.FleetTelemetry.{MqttHandler, Session}
  alias TeslaMate.Log.Position
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Vehicles.Vehicle.Summary

  @vin "5YJ3E1EA7KF000004"

  # REST 回應由 ApiMock 提供；每車 Session、狀態機、寫庫與 PubSub 都用正式模組。
  defmodule Api do
    defdelegate get_vehicle(name, vin), to: ApiMock
    defdelegate get_vehicle_with_state(name, vin), to: ApiMock
    defdelegate get_vehicle_with_state(name, vin, opts), to: ApiMock

    def stream(_name, vin, receiver),
      do: Session.start_link(vin: vin, receiver: receiver, window_ms: 10)
  end

  test "原始 MQTT 觀測驅動行程，並補齊行駛寫庫與摘要的海拔", %{test: name} do
    start_supervised!(Session.registry_spec())
    start_supervised!({TelemetryMock, name: name_for(name, :telemetry), connected: true})
    start_supervised!({LocationsMock, name: name_for(name, :locations), pid: self()})

    TerrainMock.declare([{{25.03, 121.56}, {:ok, 327}}])
    on_exit(fn -> TerrainMock.declare([]) end)

    {:ok, car} = Log.create_car(%{eid: 42, vid: 1000, model: "3", vin: @vin})
    :ok = Vehicle.subscribe_to_summary(car.id)

    now = DateTime.to_unix(DateTime.utc_now(), :millisecond)
    api = name_for(name, :api)

    start_supervised!(
      {ApiMock,
       name: api, pid: self(), events: [{:ok, online_event(now)}, held({:error, :closed})]}
    )

    start_supervised!(
      {Vehicle,
       name: name,
       car: car,
       deps_api: {Api, api},
       deps_locations: {LocationsMock, name_for(name, :locations)},
       deps_telemetry: {TelemetryMock, name_for(name, :telemetry)}}
    )

    assert_receive %Summary{state: :online}
    assert_receive :continue?
    assert {:ok, handler} = MqttHandler.init(topic_base: "telemetry")

    for {field, payload} <- [
          {"Location", ~s({"latitude":25.03,"longitude":121.56})},
          {"VehicleSpeed", "20"},
          {"Gear", ~s("ShiftStateD")}
        ] do
      assert {:ok, ^handler} =
               MqttHandler.handle_message(["telemetry", @vin, "v", field], payload, handler)
    end

    assert_receive %Summary{state: :driving, speed: 32} = summary
    assert summary.elevation == 327

    assert %Position{elevation: 327, speed: 32, latitude: lat, longitude: lng} =
             Repo.one!(from p in Position, where: p.car_id == ^car.id and not is_nil(p.drive_id))

    assert Decimal.equal?(lat, Decimal.new("25.03"))
    assert Decimal.equal?(lng, Decimal.new("121.56"))
    send(api, :continue)
  end

  test "原始 MQTT 僅送電量時保留既有 REST 位置、海拔與里程", %{test: name} do
    start_supervised!(Session.registry_spec())
    start_supervised!({TelemetryMock, name: name_for(name, :telemetry), connected: true})
    start_supervised!({LocationsMock, name: name_for(name, :locations), pid: self()})

    TerrainMock.declare([{{90.0, 45.0}, {:ok, 88}}])
    on_exit(fn -> TerrainMock.declare([]) end)

    {:ok, car} = Log.create_car(%{eid: 43, vid: 1001, model: "3", vin: @vin})
    :ok = Vehicle.subscribe_to_summary(car.id)

    now = DateTime.to_unix(DateTime.utc_now(), :millisecond)
    api = name_for(name, :api)

    online =
      online_event(now,
        drive_state: %{timestamp: now, latitude: 90, longitude: 45, heading: 180, power: 0},
        charge_state: %{timestamp: now, battery_level: 55},
        vehicle_state: %{timestamp: now, car_version: "", odometer: 100.0}
      )

    start_supervised!(
      {ApiMock, name: api, pid: self(), events: [{:ok, online}, held({:error, :closed})]}
    )

    start_supervised!(
      {Vehicle,
       name: name,
       car: car,
       deps_api: {Api, api},
       deps_locations: {LocationsMock, name_for(name, :locations)},
       deps_telemetry: {TelemetryMock, name_for(name, :telemetry)}}
    )

    assert_receive %Summary{state: :online, latitude: 90, longitude: 45, elevation: 88}
    assert_receive :continue?
    assert {:ok, handler} = MqttHandler.init(topic_base: "telemetry")

    assert {:ok, ^handler} =
             MqttHandler.handle_message(["telemetry", @vin, "v", "Soc"], "63", handler)

    assert_receive %Summary{
      state: :online,
      battery_level: 63,
      latitude: 90,
      longitude: 45,
      heading: 180,
      elevation: 88,
      odometer: 160.93
    }

    send(api, :continue)
  end

  defp name_for(test, role), do: :"#{role}_#{test}"
end
