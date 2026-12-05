defmodule TeslaMate.Vehicles.Vehicle.ReadModelTest do
  use ExUnit.Case, async: true

  alias TeslaApi.Stream.Data, as: StreamData
  alias TeslaApi.Vehicle
  alias TeslaApi.Vehicle.State.{Charge, Drive, VehicleState}
  alias TeslaMate.FleetTelemetry.Signals
  alias TeslaMate.Locations.GeoFence
  alias TeslaMate.Vehicles.Vehicle.ReadModel

  defp polled_model(ts \\ 1_704_067_200_000) do
    vehicle = %Vehicle{
      state: "online",
      display_name: "Model 3",
      drive_state: %Drive{
        timestamp: ts,
        latitude: 25.033,
        longitude: 121.565,
        heading: 120,
        speed: 0,
        power: -11,
        shift_state: "P"
      },
      charge_state: %Charge{timestamp: ts, battery_level: 60},
      vehicle_state: %VehicleState{timestamp: ts, odometer: 10_000.0}
    }

    ReadModel.new()
    |> ReadModel.observe_poll(vehicle)
    |> ReadModel.put_geofence(%GeoFence{name: "Home"})
    |> ReadModel.put_terrain_elevation(42, {25.033, 121.565})
  end

  test "局部 Stream.Data（預設 observed: nil）不覆寫既有 REST 位置、圍欄、地形海拔與里程" do
    model = polled_model()
    frame = %StreamData{time: ~U[2024-01-01 00:00:05Z], soc: 63}

    updated = ReadModel.observe_frame(model, frame)
    shown = ReadModel.shown(updated, true)

    assert shown.battery_level == 63
    assert shown.latitude == 25.033
    assert shown.longitude == 121.565
    assert shown.heading == 120
    assert shown.geofence == %GeoFence{name: "Home"}
    assert shown.elevation == 42
    assert shown.odometer == 10_000.0
    assert shown.speed == 0
    assert shown.power == -11
    assert shown.shift_state == "P"
    assert ReadModel.position(updated) == {25.033, 121.565}
    assert ReadModel.terrain_current?(updated)
    refute ReadModel.stream_elevation?(updated)
  end

  test "Signals.stream_data/2 只更新有收到的遙測欄位，明確的 null 仍可清除該欄位" do
    model = polled_model()

    soc_only = Signals.stream_data(%{soc: 64.0}, ~U[2024-01-01 00:00:05Z])
    after_soc = ReadModel.observe_frame(model, soc_only)
    shown_soc = ReadModel.shown(after_soc, true)

    assert shown_soc.battery_level == 64
    assert shown_soc.latitude == 25.033
    assert shown_soc.longitude == 121.565
    assert shown_soc.heading == 120
    assert shown_soc.geofence == %GeoFence{name: "Home"}
    assert shown_soc.elevation == 42
    assert shown_soc.odometer == 10_000.0

    cleared_speed = Signals.stream_data(%{speed: nil, gear: "P"}, ~U[2024-01-01 00:00:10Z])
    after_clear = ReadModel.observe_frame(after_soc, cleared_speed)
    shown_clear = ReadModel.shown(after_clear, true)

    assert shown_clear.speed == nil
    assert shown_clear.shift_state == "P"
    assert shown_clear.battery_level == 64
    assert shown_clear.latitude == 25.033
    assert shown_clear.longitude == 121.565
    assert shown_clear.elevation == 42
  end

  test "完整快照（observed: :all）維持既有的 nil 觀測契約" do
    model = polled_model()

    snapshot = %StreamData{
      time: ~U[2024-01-01 00:00:05Z],
      soc: 61,
      est_lat: nil,
      est_lng: nil,
      elevation: nil,
      observed: :all
    }

    updated = ReadModel.observe_frame(model, snapshot)
    shown = ReadModel.shown(updated, true)

    assert shown.battery_level == 61
    assert shown.latitude == nil
    assert shown.longitude == nil
    assert shown.speed == nil
    assert shown.power == nil
  end
end
