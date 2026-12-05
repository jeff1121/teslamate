defmodule TeslaMate.Vehicles.Vehicle.TelemetryTest do
  use TeslaMate.VehicleCase, async: false

  import ExUnit.CaptureLog

  alias TeslaApi.Stream.Data, as: Observation
  alias TeslaMate.Locations.GeoFence
  alias TeslaMate.Log.{Car, Drive}
  alias TeslaMate.Settings.CarSettings
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Vehicles.Vehicle.{Clock, Summary}

  defmodule ProbeClock do
    @behaviour Clock
    @impl true
    defdelegate utc_now(), to: Clock.Scaled
    @impl true
    defdelegate diff_seconds(a, b), to: Clock.Scaled

    # 加速初次休眠輪詢，但讓探測自然逾時晚於這個案例的斷言。
    @impl true
    def fetch_timeout(n, :seconds) when n in [0, 300], do: 0
    def fetch_timeout(_n, _unit), do: 5_000
  end

  defmodule DrivePollingClock do
    @behaviour Clock
    @impl true
    defdelegate utc_now(), to: Clock.Scaled
    @impl true
    defdelegate diff_seconds(a, b), to: Clock.Scaled

    # 將純 REST 與混合模式的週期拉開，讓測試可觀察實際呼叫順序。
    @impl true
    def fetch_timeout(15, :seconds), do: 100
    def fetch_timeout(60, :seconds), do: 400
    def fetch_timeout(n, unit), do: Clock.Scaled.fetch_timeout(n, unit)
  end

  # VIN 與 Tesla 的數值車輛識別碼不同。
  @vin "5YJ3E1EA7KF000003"

  defp ts, do: DateTime.to_unix(DateTime.utc_now(), :millisecond)

  defp car(opts) do
    %Car{
      id: :rand.uniform(65536),
      eid: 0,
      vid: 1000,
      vin: Keyword.fetch!(opts, :vin),
      model: "3",
      settings:
        struct(CarSettings, %{
          req_no_shift_state_reading: false,
          req_no_temp_reading: false,
          req_not_unlocked: true
        })
    }
  end

  describe "全域遙測停用" do
    @tag :capture_log
    test "全域停用時，仍以 REST 喚醒已儲存串流設定的車輛",
         %{test: name} do
      now = ts()

      events = [
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep"}}},
        # 一般狀態顯示在線時，直接由 REST 補齊詳細車況。
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "online"}}},
        {:get_vehicle_with_state, {:ok, online_event(now)}},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, telemetry: [enabled: false])

      assert_receive {:start_state, car, :asleep, date: _}
      assert_receive {:start_state, ^car, :online, date: _}, 1_000
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive {ApiMock, {:stream, _vin, _receiver}}, 50
    end

    @tag :capture_log
    test "停用遙測時不建立 Session，保留已儲存的單車設定", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, online_event(now + 1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, telemetry: [enabled: false], observe_requests: true)

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000"}}

      refute_receive {ApiMock, {:stream, _vin, _receiver}}, 50

      assert %Summary{car: %Car{settings: %CarSettings{use_streaming_api: true}}} =
               Vehicle.summary(name)
    end

    @tag :capture_log
    test "全域停用時，即使開啟單車設定也不建立 Session", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, online_event(now + 1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok =
        start_vehicle(name, events,
          telemetry: [enabled: false],
          settings: %{use_streaming_api: false}
        )

      assert_receive {:start_state, car, :online, date: _}

      send(name, Map.put(car.settings, :use_streaming_api, true))
      :sys.get_state(name)

      refute_receive {ApiMock, {:stream, _vin, _receiver}}, 50
    end
  end

  describe "全域遙測停用時的地形海拔" do
    setup do
      TerrainMock.declare([{{0.1, 0.1}, {:ok, 42}}])
      on_exit(fn -> TerrainMock.declare([]) end)
    end

    @tag :capture_log
    test "保留單車串流設定時，純 REST 位置仍可補齊地形海拔",
         %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, drive_event(now + 1, "D", 30)},
        {:ok, drive_event(now + 2, "D", 30)},
        {:ok, drive_event(now + 3, "P", 0)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, telemetry: [enabled: false])

      [d1, d2, d3] = Enum.map(1..3, &DateTime.from_unix!(now + &1, :millisecond))

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:start_drive, ^car}
      assert_receive {:insert_position, %Drive{} = drive, %{date: ^d1, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 42}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{elevation: 42}}}
    end
  end

  describe "全域遙測啟用" do
    @tag :capture_log
    test "只有車速、未含功率的遙測也能確認車輛醒來", %{test: name} do
      now = ts()

      events = [
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "online"}},
        {:ok, online_event(now)}
      ]

      :ok =
        start_vehicle(name, events,
          car: car(vin: @vin),
          telemetry: [connected: true],
          deps_clock: ProbeClock
        )

      assert_receive {:start_state, car, :asleep, date: _}
      assert_receive {ApiMock, {:stream, @vin, receiver}}

      receiver.(%Observation{time: DateTime.from_unix!(now, :millisecond), speed: 5})
      assert_receive {:start_state, ^car, :online, date: _}
    end

    @tag :capture_log
    test "實際收到車況才延長行駛輪詢，遙測靜默則恢復 REST", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, drive_event(now + 1, "D", 30)},
        held({:ok, drive_event(now + 2, "D", 30)}),
        held({:ok, drive_event(now + 3, "D", 30)})
      ]

      :ok =
        start_vehicle(name, events,
          car: car(vin: @vin),
          telemetry: [connected: true],
          deps_clock: DrivePollingClock
        )

      assert_receive {ApiMock, {:stream, @vin, receiver}}
      assert_receive {:start_drive, _car}
      assert_receive :continue?, 280

      receiver.(%Observation{
        time: DateTime.from_unix!(now + 2, :millisecond),
        shift_state: "D",
        speed: 20,
        est_lat: 0.1,
        est_lng: 0.1
      })

      assert_receive {:insert_position, %Drive{}, %{speed: 32}}
      send(:"api_#{name}", :continue)
      refute_receive :continue?, 200

      receiver.(:inactive)
      assert_receive :continue?, 150
      send(:"api_#{name}", :continue)
    end

    @tag :capture_log
    test "重建 Session 後不接收前一條連線晚到的觀測", %{test: name} do
      now = ts()
      :ok = start_vehicle(name, [{:ok, online_event(now)}], car: car(vin: @vin))
      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, @vin, old}}

      send(name, %{car.settings | use_streaming_api: false})
      assert_stream_disconnected()
      send(name, %{car.settings | use_streaming_api: true})
      assert_receive {ApiMock, {:stream, @vin, current}}

      time = DateTime.from_unix!(now, :millisecond)
      old.(%Observation{time: time, soc: 15})
      :sys.get_state(name)
      refute_receive {:pubsub, {:broadcast, _, _, %Summary{battery_level: 15}}}, 50

      current.(%Observation{time: time, soc: 62})
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{battery_level: 62}}}
    end

    @tag :capture_log
    test "P 檔的充電訊號只在首次出現時提前查詢", %{test: name} do
      now = ts()
      initial = online_event(now)
      response = online_event(now, display_name: "已接受 REST 回應")
      events = [{:ok, initial}, held({:ok, response}), held({:ok, response})]
      :ok = start_vehicle(name, events, car: car(vin: @vin), deps_clock: ProbeClock)
      assert_receive {ApiMock, {:stream, @vin, receiver}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      time = DateTime.from_unix!(now, :millisecond)

      receiver.(%Observation{time: time, shift_state: "P", power: -5})
      assert_receive :continue?
      send(:"api_#{name}", :continue)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{display_name: "已接受 REST 回應"}}}

      receiver.(%Observation{time: time, shift_state: "P", power: -6})
      refute_receive :continue?, 80
    end

    @tag :capture_log
    test "充電期間仍收到遙測電量，並降低 REST 輪詢頻率", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, charging_event(now + 1, "Charging", 0.0)},
        held({:ok, charging_event(now + 3, "Charging", 0.1)})
      ]

      :ok =
        start_vehicle(name, events,
          car: car(vin: @vin),
          telemetry: [connected: true],
          deps_clock: DrivePollingClock
        )

      assert_receive {ApiMock, {:stream, @vin, receiver}}

      receiver.(%Observation{
        time: DateTime.from_unix!(now, :millisecond),
        shift_state: "P",
        power: -5
      })

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

      receiver.(%Observation{time: DateTime.from_unix!(now + 2, :millisecond), soc: 63})

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{
                         state: :charging,
                         battery_level: 63,
                         latitude: +0.0,
                         longitude: +0.0
                       }}}

      refute_receive :continue?, 180
      assert_receive :continue?
      send(:"api_#{name}", :continue)
    end

    @tag :capture_log
    test "在線與充電收到僅含電量的局部遙測時，保留既有座標、圍欄、海拔與里程", %{
      test: name
    } do
      TerrainMock.declare([{{90.0, 45.0}, {:ok, 128}}])
      on_exit(fn -> TerrainMock.declare([]) end)

      now = ts()

      online =
        online_event(now,
          drive_state: %{timestamp: now, latitude: 90, longitude: 45, heading: 135, power: 0},
          charge_state: %{timestamp: now, battery_level: 60},
          vehicle_state: %{timestamp: now, car_version: "", odometer: 100.0}
        )

      charging =
        online_event(now + 10,
          drive_state: %{
            timestamp: now + 10,
            latitude: 90,
            longitude: 45,
            heading: 135,
            power: -11
          },
          charge_state: %{
            timestamp: now + 10,
            charging_state: "Charging",
            charge_energy_added: 0.0,
            battery_level: 60
          },
          vehicle_state: %{timestamp: now + 10, car_version: "", odometer: 100.0}
        )

      events = [{:ok, online}, held({:ok, charging}), fn -> Process.sleep(10_000) end]

      :ok =
        start_vehicle(name, events,
          car: car(vin: @vin),
          telemetry: [connected: true],
          deps_clock: DrivePollingClock
        )

      assert_receive {ApiMock, {:stream, @vin, receiver}}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{
                         state: :online,
                         battery_level: 60,
                         latitude: 90,
                         longitude: 45,
                         heading: 135,
                         geofence: %GeoFence{name: "South Pole"},
                         elevation: 128,
                         odometer: 160.93
                       }}}

      assert_receive :continue?

      receiver.(%Observation{time: DateTime.from_unix!(now + 5, :millisecond), soc: 63})

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{
                         state: :online,
                         battery_level: 63,
                         latitude: 90,
                         longitude: 45,
                         heading: 135,
                         geofence: %GeoFence{name: "South Pole"},
                         elevation: 128,
                         odometer: 160.93
                       }}}

      send(:"api_#{name}", :continue)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

      receiver.(%Observation{time: DateTime.from_unix!(now + 20, :millisecond), soc: 64})

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{
                         state: :charging,
                         battery_level: 64,
                         latitude: 90,
                         longitude: 45,
                         heading: 135,
                         geofence: %GeoFence{name: "South Pole"},
                         elevation: 128,
                         odometer: 160.93
                       }}}
    end

    @tag :capture_log
    test "僅含檔位的局部遙測啟動行程時，不覆寫既有車輛回應的位置與里程", %{test: name} do
      now = ts()

      online =
        online_event(now,
          drive_state: %{timestamp: now, latitude: 90, longitude: 45, heading: 90, power: 0},
          charge_state: %{timestamp: now, battery_level: 72},
          vehicle_state: %{timestamp: now, car_version: "", odometer: 250.0}
        )

      events = [{:ok, online}, held({:ok, online})]

      :ok = start_vehicle(name, events, car: car(vin: @vin), telemetry: [connected: true])

      assert_receive {ApiMock, {:stream, @vin, receiver}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive :continue?

      receiver.(%Observation{time: DateTime.from_unix!(now + 5, :millisecond), shift_state: "D"})
      assert_receive {:start_drive, _car}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{
                         state: :driving,
                         shift_state: "D",
                         latitude: 90,
                         longitude: 45,
                         heading: 90,
                         battery_level: 72,
                         odometer: 402.34
                       }}}

      {:driving, data} = :sys.get_state(name)
      assert data.last_response.drive_state.latitude == 90
      assert data.last_response.drive_state.longitude == 45
      assert data.last_response.charge_state.battery_level == 72
      assert data.last_response.vehicle_state.odometer == 250.0

      send(:"api_#{name}", :continue)
    end

    @tag :capture_log
    test "以 VIN 而不是數值識別碼建立 Session", %{test: name} do
      now = ts()
      events = [{:ok, online_event(now)}, {:ok, online_event(now + 1)}]

      :ok = start_vehicle(name, events, car: car(vin: @vin))

      assert_receive {ApiMock, {:stream, @vin, receiver}} when is_function(receiver, 1)
    end

    @tag :capture_log
    test "Session 無法啟動時持續 REST 輪詢", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, online_event(now + 1)},
        {:ok, online_event(now + 2)},
        fn -> Process.sleep(10_000) end
      ]

      :ok =
        start_vehicle(name, events,
          car: car(vin: @vin),
          stream: [{:error, :telemetry_unavailable}],
          observe_requests: true
        )

      vehicle = Process.whereis(name)

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:stream, @vin, _receiver}}
      assert_receive {ApiMock, {:get_vehicle_with_state, @vin}}
      assert_receive {ApiMock, {:get_vehicle_with_state, @vin}}

      # 車輛狀態機沒有崩潰或重新啟動。
      assert Process.whereis(name) == vehicle
      assert %Summary{state: :online} = Vehicle.summary(name)
    end

    test "連線失敗的日誌不含 VIN", %{test: name} do
      now = ts()
      events = [{:ok, online_event(now)}, {:ok, online_event(now + 1)}]

      log =
        capture_log([level: :debug], fn ->
          :ok =
            start_vehicle(name, events,
              car: car(vin: @vin),
              stream: [{:error, :telemetry_disabled}]
            )

          assert_receive {ApiMock, {:stream, @vin, _receiver}}
          assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
          assert_receive {ApiMock, {:stream, @vin, _receiver}}
        end)

      refute log =~ @vin
    end

    @tag :capture_log
    test "Session 異常結束後由後續輪詢重建，不立即反覆連線", %{test: name} do
      now = ts()

      events = [
        {:ok, online_event(now)},
        {:ok, online_event(now + 1)},
        held({:ok, online_event(now + 2)}),
        {:ok, online_event(now + 3)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, car: car(vin: @vin), stream: [:stub])

      vehicle = Process.whereis(name)

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:stream, @vin, _receiver}}
      assert_receive {ApiMock, {:stream_stub, stub}}
      assert_receive :continue?

      :ok = ApiMock.crash_stream(stub)
      :sys.get_state(name)

      # Session 結束不會終止車輛，也不會立即重開。
      assert Process.whereis(name) == vehicle
      refute_receive {ApiMock, {:stream, _vin, _receiver}}, 50

      send(:"api_#{name}", :continue)

      # 下一筆接受的輪詢回應只建立一次 Session。
      assert_receive {ApiMock, {:stream, @vin, _receiver}}
      refute_receive {ApiMock, {:stream, _vin, _receiver}}, 50
      assert Process.whereis(name) == vehicle
    end

    @tag :capture_log
    test "關閉單車串流設定時非同步結束 Session",
         %{test: name} do
      now = ts()
      events = [{:ok, online_event(now)}, {:ok, online_event(now + 1)}]

      :ok = start_vehicle(name, events, car: car(vin: @vin))

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, @vin, _receiver}}
      refute_stream_disconnected(20)

      send(name, Map.put(car.settings, :use_streaming_api, false))

      assert_stream_disconnected()
    end
  end
end
