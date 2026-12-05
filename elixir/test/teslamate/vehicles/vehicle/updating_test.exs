defmodule TeslaMate.Vehicles.Vehicle.UpdatingTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Vehicles.Vehicle.Summary

  # 「logs an update cycle」在安裝完成前會輪詢 3 次 `installing`，每次相隔
  # `default_interval/0`（`Clock.Scaled` 下 1 秒 ＝ 1 毫秒）；其餘為固定的短間隔。
  # 逾時 = 固定餘裕 200 毫秒 + 3 次輪詢，隨輪詢預設值調整，不全域放寬。
  @installing_polls 3
  defp finish_update_timeout, do: 200 + @installing_polls * Vehicle.default_interval()

  @tag :capture_log
  test "logs an update cycle", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:snapshot,
       {:ok, update_event(now_ts - 1, "available", nil, update_version: "2019.8.5 3aaa23d")}},
      {:ok, update_event(now_ts, "installing", "2019.8.4 530d1d3")},
      {:ok, update_event(now_ts + 1, "installing", "2019.8.4 530d1d3")},
      {:ok, update_event(now_ts + 2, "installing", "2019.8.4 530d1d3")},
      {:ok, %TeslaApi.Vehicle{state: "online", vehicle_state: nil}},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "offline"}},
      {:ok, update_event(now_ts + 5, "installing", "2019.8.4 530d1d3")},
      {:ok, update_event(now_ts + 6, "", "2019.8.5 3aaa23d")},
      fn -> Process.sleep(10_000) end
    ]

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    end_date = DateTime.from_unix!(now_ts + 6, :millisecond)

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    d0 = DateTime.from_unix!(now_ts - 1, :millisecond)
    assert_receive {:start_state, car_id, :online, date: ^d0}, 600
    assert_receive {:insert_position, ^car_id, %{}}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{
                       state: :online,
                       since: s0,
                       update_available: true,
                       update_version: "2019.8.5"
                     }}}

    assert_receive {:start_update, ^car_id, [date: ^start_date]}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{state: :updating, since: s1, version: "2019.8.4"}}}

    assert DateTime.diff(s0, s1, :nanosecond) < 0

    assert_receive {:finish_update, _update_id, "2019.8.5 3aaa23d", date: ^end_date},
                   finish_update_timeout()

    d1 = DateTime.from_unix!(now_ts + 6, :millisecond)
    assert_receive {:start_state, ^car_id, :online, date: ^d1}
    assert_receive {:insert_position, ^car_id, %{}}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{state: :online, since: s2, version: "2019.8.5"}}}

    assert s2 == d1

    # the update record must not outlive the :updating state
    assert {:online, %{current_update: nil}} = :sys.get_state(name)

    refute_receive _
  end

  @tag :capture_log
  test "broadcasts the installation progress on every poll", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    installing = fn ts, install_perc ->
      vehicle = update_event(ts, "installing", "2019.8.4 530d1d3")
      software_update = %{vehicle.vehicle_state.software_update | install_perc: install_perc}
      %{vehicle | vehicle_state: %{vehicle.vehicle_state | software_update: software_update}}
    end

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, installing.(now_ts, 10)},
      held({:ok, installing.(now_ts + 1, 60)}),
      held({:ok, installing.(now_ts + 2, 80)}),
      held({:ok, update_event(now_ts + 3, "", "2019.8.5 3aaa23d")}),
      fn -> Process.sleep(10_000) end
    ]

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    end_date = DateTime.from_unix!(now_ts + 3, :millisecond)

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    assert_receive {:start_state, car_id, :online, date: ^start_date}
    assert_receive {:insert_position, ^car_id, %{}}
    assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :online}}}
    assert_receive {:start_update, ^car_id, date: ^start_date}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{state: :updating, update_status: "installing", install_perc: 10}}}

    for install_perc <- [60, 80] do
      assert_receive :continue?
      refute_receive {:pubsub, _}
      send(:"api_#{name}", :continue)

      assert_receive {:pubsub,
                      {:broadcast, _server, _topic,
                       %Summary{
                         state: :updating,
                         update_status: "installing",
                         install_perc: ^install_perc
                       }}}
    end

    assert_receive :continue?
    refute_receive {:pubsub, _}
    send(:"api_#{name}", :continue)

    assert_receive {:finish_update, _update_id, "2019.8.5 3aaa23d", date: ^end_date}

    assert_receive {:start_state, ^car_id, :online, date: ^end_date}
    assert_receive {:insert_position, ^car_id, %{}}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic, %Summary{state: :online, version: "2019.8.5"}}}

    refute_receive _
  end

  @tag :capture_log
  test "logs an update if the status is not empty", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts - 2)},
      {:ok, update_event(now_ts - 1, "available", nil, update_version: "2019.8.5 3aaa23d")},
      {:ok, update_event(now_ts, "installing", "2019.8.4 530d1d3")},
      {:ok, update_event(now_ts + 1, "foo", "2019.8.5 3aaa23d")},
      fn -> Process.sleep(10_000) end
    ]

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    end_date = DateTime.from_unix!(now_ts + 1, :millisecond)

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    d0 = DateTime.from_unix!(now_ts - 1, :millisecond)
    assert_receive {:start_state, car_id, :online, date: ^d0}, 600
    assert_receive {:insert_position, ^car_id, %{}}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{
                       state: :online,
                       since: s0,
                       update_available: true,
                       update_version: "2019.8.5"
                     }}}

    assert_receive {:start_update, ^car_id, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :updating, since: s1}}}
    assert DateTime.diff(s0, s1, :nanosecond) < 0
    assert_receive {:finish_update, _update_id, "2019.8.5 3aaa23d", date: ^end_date}, 200

    d1 = DateTime.from_unix!(now_ts + 1, :millisecond)
    assert_receive {:start_state, ^car_id, :online, date: ^d1}
    assert_receive {:insert_position, ^car_id, %{}}
    assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :online, since: s2}}}
    assert s2 == d1

    refute_receive _
  end

  @tag :capture_log
  test "cancels an update", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts - 2)},
      {:ok,
       update_event(now_ts, "installing", "2019.8.4 530d1d3", update_version: "2019.8.5 3aaa23d")},
      {:ok,
       update_event(now_ts + 10, "available", "2019.8.4 530d1d3",
         update_version: "2019.8.5 3aaa23d"
       )},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    d0 = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car_id, :online, date: ^d0}
    assert_receive {:insert_position, ^car_id, %{}}
    assert_receive {:pubsub, {:broadcast, _server, _topic, %Summary{state: :online}}}

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_update, ^car_id, date: ^date}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{state: :updating, version: "2019.8.4", update_version: "2019.8.5"}}}

    assert_receive {:cancel_update, %TeslaMate.Log.Update{}}, 200

    d1 = DateTime.from_unix!(now_ts + 10, :millisecond)
    assert_receive {:start_state, ^car_id, :online, date: ^d1}, 600
    assert_receive {:insert_position, ^car_id, %{}}

    assert_receive {:pubsub,
                    {:broadcast, _server, _topic,
                     %Summary{state: :online, version: "2019.8.4", update_version: "2019.8.5"}}}

    refute_receive _
  end
end
