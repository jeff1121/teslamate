defmodule TeslaMate.Vehicles.VehicleTest do
  use TeslaMate.VehicleCase, async: true

  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Log.{Car, Drive, Update}

  describe "starting" do
    test "以車輛 VIN 查詢狀態及即時資料", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      :ok =
        start_vehicle(name, [{:ok, online_event(timestamp)}],
          observe_requests: true,
          settings: %{use_streaming_api: false}
        )

      assert_receive {ApiMock, {:get_vehicle, "1000"}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000"}}
    end

    @tag :capture_log
    test "單車定位遭拒後只用無定位請求，連重試失敗也保留降級", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      online = {:ok, online_event(timestamp)}

      :ok =
        start_vehicle(
          name,
          [online, {:error, :location_access_denied}, {:error, :timeout}, online],
          observe_requests: true,
          settings: %{use_streaming_api: false}
        )

      assert_receive {ApiMock, {:get_vehicle, "1000"}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000"}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000", [include_location: false]}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000", [include_location: false]}}

      assert_receive {:pubsub,
                      {:broadcast, _, _, %Summary{state: :online, latitude: nil, longitude: nil}}}

      refute_received {:insert_position, _, _}
    end

    @tag :capture_log
    test "無座標也能上線與發布電量，不新增位置或查地址", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      online =
        online_event(timestamp,
          drive_state: %{latitude: nil, longitude: nil},
          charge_state: %{battery_level: 66, timestamp: timestamp}
        )

      :ok = start_vehicle(name, [{:ok, online}], settings: %{use_streaming_api: false})

      assert_receive {:start_state, %Car{}, :online, date: _}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, battery_level: 66, latitude: nil}}}

      refute_received {:insert_position, _, _}
      refute_received {:find_address, _, _}
    end

    test "無座標的新充電仍發布電量與狀態，但不建立充電歷程", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      online =
        online_event(timestamp,
          drive_state: %{latitude: nil, longitude: nil},
          charge_state: %{charging_state: "Charging", battery_level: 66, timestamp: timestamp}
        )

      :ok =
        start_vehicle(name, [{:ok, online}],
          settings: %{use_streaming_api: false},
          deps_clock: Vehicle.Clock.Real
        )

      assert_receive {:pubsub,
                      {:broadcast, _, _, %Summary{charging_state: "Charging", battery_level: 66}}}

      refute_receive {:start_charging_process, _, _, _}
      refute_received {:find_address, _, _}
    end

    @tag :capture_log
    test "缺結束座標時仍完成已建立的充電歷程", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      charging =
        online_event(timestamp,
          charge_state: %{
            charging_state: "Charging",
            battery_level: 66,
            ideal_battery_range: 120,
            timestamp: timestamp
          }
        )

      completed =
        online_event(timestamp + 1_000,
          drive_state: %{latitude: nil, longitude: nil},
          charge_state: %{
            charging_state: "Complete",
            battery_level: 70,
            ideal_battery_range: 130,
            timestamp: timestamp + 1_000
          }
        )

      :ok =
        start_vehicle(name, [{:ok, charging}, {:ok, charging}, {:ok, completed}],
          settings: %{use_streaming_api: false}
        )

      assert_receive {:insert_position, %Car{}, %{latitude: +0.0, longitude: +0.0}}
      assert_receive {:start_charging_process, %Car{}, %{latitude: +0.0, longitude: +0.0}, _opts}
      assert_receive {:complete_charging_process, %TeslaMate.Log.ChargingProcess{}}
      refute_received {:insert_position, _, _}
    end

    for reason <- [:payment_required, :forbidden, :partner_not_registered, :incorrect_region] do
      @tag :capture_log
      @tag failure: reason
      test "Fleet #{reason} 的長退避不會被手動請求繞過", %{test: name, failure: reason} do
        :ok =
          start_vehicle(name, [{:error, reason}],
            observe_requests: true,
            settings: %{use_streaming_api: false}
          )

        assert_receive {ApiMock, {:get_vehicle, "1000"}}
        assert_receive {:pubsub, {:broadcast, _, _, %Summary{healthy: false}}}
        assert GenStateMachine.call(name, :suspend_logging) == {:error, reason}
        refute_receive {ApiMock, {_action, "1000"}}, 120
      end
    end

    @tag :capture_log
    test "手動查詢遇到限流後，再次請求不會接觸上游", %{test: name} do
      timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      online = {:ok, online_event(timestamp)}
      events = [online, online, {:error, :too_many_requests, 900}]

      :ok =
        start_vehicle(name, events,
          observe_requests: true,
          settings: %{use_streaming_api: false},
          deps_clock: Vehicle.Clock.Real
        )

      assert_receive {ApiMock, {:get_vehicle, "1000"}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000"}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert GenStateMachine.call(name, :suspend_logging) == {:error, {:too_many_requests, 900}}
      assert_receive {ApiMock, {:get_vehicle_with_state, "1000"}}
      assert GenStateMachine.call(name, :suspend_logging) == {:error, {:too_many_requests, 900}}
      refute_received {ApiMock, {_action, "1000"}}
    end

    test "does not fetch again after an import completes", %{test: name} do
      parent = self()

      events = [
        fn ->
          send(parent, :import_fetch)
          {:error, :import_complete}
        end
      ]

      :ok = start_vehicle(name, events, import?: true)

      assert_receive :import_fetch
      refute_receive :import_fetch, 100
    end

    @tag :capture_log
    test "handles unknown and faulty states", %{test: name} do
      events = [
        {:ok, %TeslaApi.Vehicle{state: "unknown"}},
        {:error, %TeslaApi.Error{reason: :boom, message: "boom"}}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :unavailable, healthy: true}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{healthy: false, state: :unavailable}}}

      refute_receive _
    end

    test "handles online state", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    test "handles offline state", %{test: name} do
      events = [
        {:ok, %TeslaApi.Vehicle{state: "offline"}}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, _car, :offline, [date: _]}
      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :offline}}}

      refute_receive _
    end

    test "handles asleep state", %{test: name} do
      events = [
        {:ok, %TeslaApi.Vehicle{state: "asleep"}}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, _car, :asleep, [date: _]}
      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :asleep}}}

      refute_receive _
    end
  end

  describe "resume_logging/1" do
    alias TeslaMate.Vehicles.Vehicle

    test "does nothing of already online", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert :ok = Vehicle.resume_logging(name)

      refute_receive _
    end

    test "increases polling frequency if asleep", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, online_event(now_ts)}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :asleep, [date: _]}
      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :asleep}}}

      assert :ok = Vehicle.resume_logging(name)

      assert_receive {:start_state, ^car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    test "increases polling frequency if offline", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, %TeslaApi.Vehicle{state: "offline"}},
        {:ok, online_event(now_ts)}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :offline, [date: _]}
      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :offline}}}

      assert :ok = Vehicle.resume_logging(name)

      assert_receive {:start_state, ^car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end
  end

  describe "settings change" do
    alias TeslaMate.Vehicles.Vehicle
    alias TeslaMate.Settings.CarSettings

    test "applies new sleep settings", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)}
      ]

      :ok =
        start_vehicle(name, events,
          settings: %{
            suspend_after_idle_min: 999_999_999,
            suspend_min: 10_000,
            use_streaming_api: false
          }
        )

      # Online
      assert_receive {:start_state, %Car{id: car_id} = car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :online}}}

      refute_receive _, 500

      # Reduce suspend_after_idle_min
      send(name, %CarSettings{
        suspend_after_idle_min: 1,
        suspend_min: 10_000,
        use_streaming_api: false
      })

      assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :suspended}}}

      assert_receive {:insert_position,
                      %Car{
                        id: ^car_id,
                        settings: %CarSettings{suspend_after_idle_min: 1, suspend_min: 10_000}
                      }, %{}}

      refute_receive _
    end
  end

  describe "error handling" do
    @tag :capture_log
    test "restarts if the eid changed", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:error, :vehicle_not_found}
      ]

      :ok = start_vehicle(name, events)

      # Online
      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: true}}}

      # Too many errors
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: false}}}

      # Killed
      assert_receive {VehiclesMock, :kill}
    end

    @tag :capture_log
    test "reports the health status", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:error, :unknown}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: true}}}

      # ...

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: false}}}, 1000
    end

    @tag :capture_log
    test "falls back to vehicle state when vehicle data is unavailable while streaming", %{
      test: name
    } do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:error, :vehicle_unavailable},
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep"}}}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive {:start_state, ^car, :asleep, [date: _]}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

      refute_receive _
    end

    @tag :capture_log
    test "handles timeout errors", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:error, :timeout},
        {:error, :timeout},
        {:error, :timeout},
        {:error, :timeout},
        {:ok, online_event(now_ts + 2)},
        {:ok, online_event(now_ts + 3)},
        {:error, :timeout},
        {:error, :timeout},
        {:error, :closed},
        {:error, :closed},
        {:error, :timeout},
        {:ok, online_event(now_ts + 4)},
        {:ok, online_event(now_ts + 5)}
      ]

      :ok = start_vehicle(name, events)

      # Online
      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: true}}}

      refute_receive _, 100
    end

    @tag :capture_log
    test "notices if vehicle is in service ", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts - 1)},
        {:ok, online_event(now_ts)},
        {:error, :vehicle_in_service},
        {:ok, online_event(now_ts + 1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      # Online
      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: true}}}

      refute_receive _, 400
    end

    test "ends a drive if vehicle is in service", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts - 1)},
        {:ok, drive_event(now_ts + 0, "D", 5)},
        {:ok, drive_event(now_ts + 1, "D", 50)},
        {:error, :vehicle_in_service},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car}
      assert_receive {:insert_position, drive, %{longitude: 0.1, speed: 8}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 80}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()
      assert_receive {:"$websockex_cast", :disconnect}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :start}}}

      refute_receive _
    end

    test "does not look up addresses of a drive deleted on closing", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts - 1)},
        {:ok, drive_event(now_ts + 0, "D", 5)},
        {:error, :vehicle_in_service}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_drive, _car}
      assert_receive {:close_drive, %Drive{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :start}}}

      refute_received {:find_address, _, _}
      refute_received {:update_drive, _, _}
    end

    @tag :capture_log
    test "stops polling if signed out", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:error, :not_signed_in},
        # next events shall just show that polling stops
        {:ok, online_event(now_ts + 2)},
        {:ok, online_event(now_ts + 3)}
      ]

      :ok = start_vehicle(name, events)

      # Online
      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, healthy: true}}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :start, healthy: false}}}

      refute_receive _
    end

    @tag :capture_log
    test "broadcasts the summary when the health check succeeds again", %{test: name} do
      events = [
        {:ok, %TeslaApi.Vehicle{state: "asleep"}}
      ]

      :ok = start_vehicle(name, events)

      fuse_name =
        TestHelper.eventually(
          fn ->
            assert %Summary{state: :asleep, healthy: true, car: %Car{id: id}} =
                     Vehicle.summary(name)

            :"#{Vehicle}_#{id}_api_error"
          end,
          delay: 10
        )

      assert_receive {:start_state, _car, :asleep, [date: _]}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep, healthy: true}}}

      :ok = :fuse.circuit_disable(fuse_name)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep, healthy: false}}}

      :ok = :fuse.circuit_enable(fuse_name)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep, healthy: true}}}

      refute_receive _
    end
  end

  describe "summary" do
    test "returns the summary if no api request was completed yet", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        fn ->
          Process.sleep(10_000)
          {:ok, online_event(now_ts)}
        end
      ]

      :ok = start_vehicle(name, events)

      for _ <- 1..10 do
        assert %Summary{state: :unavailable, healthy: true} = Vehicle.summary(name)
      end
    end

    test "returns the summary even if the api call is blocked", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        fn ->
          Process.sleep(10_000)
          {:ok, online_event(now_ts + 2)}
        end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}

      for _ <- 1..10 do
        assert %Summary{state: :online, healthy: true} = Vehicle.summary(name)
      end
    end

    for state <- ["asleep", "offline"], display_name <- [nil, ""] do
      @tag :capture_log
      test "keeps the display name if #{state} without vehicle data reports #{inspect(display_name)}",
           %{test: name} do
        now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
        state = unquote(state)

        events = [
          {:ok, online_event(now_ts, display_name: "foo")},
          {:error, :vehicle_unavailable},
          {:get_vehicle,
           {:ok, %TeslaApi.Vehicle{state: state, display_name: unquote(display_name)}}}
        ]

        :ok = start_vehicle(name, events)

        assert_receive {:start_state, car, :online, date: _}
        assert_receive {ApiMock, {:stream, 1000, _}}
        assert_receive {:insert_position, ^car, %{}}

        assert_receive {:pubsub,
                        {:broadcast, _, _, %Summary{state: :online, display_name: "foo"}}}

        state = String.to_existing_atom(state)
        assert_receive {:start_state, ^car, ^state, [date: _]}
        assert_receive {:"$websockex_cast", :disconnect}

        assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: ^state, display_name: "foo"}}}

        refute_receive _
      end
    end

    @tag :capture_log
    test "shows the display name of an asleep response without vehicle data", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts, display_name: "foo")},
        {:error, :vehicle_unavailable},
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep", display_name: "bar"}}}
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, display_name: "foo"}}}

      assert_receive {:start_state, ^car, :asleep, [date: _]}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep, display_name: "bar"}}}
      # the observed name is broadcast once the response is handled
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :start, display_name: "bar"}}}

      refute_receive _
    end

    test "shows a blank display name of a poll with vehicle data", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts, display_name: "foo")},
        {:ok, online_event(now_ts + 1, display_name: nil)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, display_name: "foo"}}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, display_name: nil}}}

      refute_receive _
    end
  end

  describe "updates" do
    test "logs the current software version at first startup", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok,
         online_event(now_ts,
           vehicle_state: %{timestamp: now_ts, car_version: "42.42.42.0 b2ab650"}
         )}
      ]

      :ok = start_vehicle(name, events, last_update: nil)
      date = DateTime.from_unix!(now_ts, :millisecond)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:insert_missed_update, ^car, "42.42.42.0 b2ab650", date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    test "logs missing updates", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok,
         online_event(now_ts,
           vehicle_state: %{timestamp: now_ts, car_version: "2020.12.10 e0ccfda3d911"}
         )}
      ]

      :ok = start_vehicle(name, events, last_update: %Update{version: "2020.12.5 e2179e0650f0"})
      date = DateTime.from_unix!(now_ts, :millisecond)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:insert_missed_update, ^car, "2020.12.10 e0ccfda3d911", date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    test "does not log updates <= current version", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok,
         online_event(now_ts + 1, vehicle_state: %{car_version: "2019.40.10.7 ad132c7b057e"})},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, online_event(now_ts + 2)},
        {:ok, online_event(now_ts + 3, vehicle_state: %{car_version: "2019.40.10.6"})},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, online_event(now_ts + 4)},
        {:ok, online_event(now_ts + 5, vehicle_state: %{car_version: "2019.40.2.6"})},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, online_event(now_ts + 6)},
        {:ok, online_event(now_ts + 7, vehicle_state: %{car_version: "2019.40.9"})},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}},
        {:ok, %TeslaApi.Vehicle{state: "asleep"}}
      ]

      :ok =
        start_vehicle(name, events,
          settings: %{use_streaming_api: false},
          last_update: %Update{version: "2019.40.10.7 ad132c7b057e"}
        )

      for _ <- 1..4 do
        assert_receive {:start_state, car, :online, date: _}
        assert_receive {:insert_position, ^car, %{}}
        assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
        assert_receive {:start_state, ^car, :asleep, [date: _]}
        assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}
      end

      refute_receive _
    end

    @tag :capture_log
    test "handles unexpected :car_version's", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts, vehicle_state: %{car_version: nil})}
      ]

      :ok = start_vehicle(name, events, last_update: nil)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _, 100
    end
  end
end
