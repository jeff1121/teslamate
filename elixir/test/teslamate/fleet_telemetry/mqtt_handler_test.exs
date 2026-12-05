defmodule TeslaMate.FleetTelemetry.MqttHandlerTest do
  # 測試接縫只有 `MqttHandler.handle_message/3`：注入已分割的原始 topic 與 JSON，
  # 觀察每車 `Session` 的 receiver 輸出。全部使用合成資料，不連線真實 broker。
  use ExUnit.Case, async: false

  alias TeslaApi.Stream.Data
  alias TeslaMate.FleetTelemetry.{MqttHandler, Session}

  @vin "5YJ3E1EA7KF000001"
  @window_ms 20

  setup do
    start_supervised!(Session.registry_spec())
    {:ok, handler} = MqttHandler.init(topic_base: "telemetry")

    %{handler: handler}
  end

  describe "逐欄位訊息聚合" do
    test "單一欄位在聚合視窗結束後輸出 Stream.Data", %{handler: handler} do
      start_session!()

      field(handler, "VehicleSpeed", "65")

      assert_receive {:stream, %Data{speed: 65}}
    end

    test "同一視窗的多個欄位合成同一幀，相容數字與數字字串，里程與速度不換算", %{handler: handler} do
      start_session!(clock: fn -> ~U[2026-05-01 12:00:00.123456Z] end)

      field(handler, "VehicleSpeed", "65.4")
      field(handler, "Odometer", ~s("12345.678"))
      field(handler, "Soc", "80.4")
      field(handler, "RatedRange", "250.6")
      field(handler, "EstBatteryRange", ~s("201.2"))
      field(handler, "GpsHeading", "270.4")

      assert_receive {:stream, data}

      assert data == %Data{
               time: ~U[2026-05-01 12:00:00.123Z],
               speed: 65,
               odometer: 12_345.678,
               soc: 80,
               range: 251,
               est_range: 201,
               heading: 270,
               est_heading: 270,
               observed: [:speed, :odometer, :soc, :range, :est_range, :heading, :est_heading]
             }

      refute_receive {:stream, _}, 60
    end

    test "同一視窗內後到的值覆寫先到的值", %{handler: handler} do
      start_session!()

      field(handler, "VehicleSpeed", "10")
      field(handler, "VehicleSpeed", "20")

      assert_receive {:stream, %Data{speed: 20}}
      refute_receive {:stream, _}, 60
    end

    test "後續視窗保留其他欄位的最近值，null 清除單一欄位", %{handler: handler} do
      start_session!()

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{soc: 80, speed: nil}}

      field(handler, "VehicleSpeed", "30")
      assert_receive {:stream, %Data{soc: 80, speed: 30}}

      field(handler, "VehicleSpeed", "null")
      assert_receive {:stream, %Data{soc: 80, speed: nil} = cleared}
      assert Data.observed?(cleared, :soc)
      assert Data.observed?(cleared, :speed)
      refute Data.observed?(cleared, :est_lat)
      refute Data.observed?(cleared, :est_lng)
      refute Data.observed?(cleared, :elevation)
    end

    test "過大的車速、續航與充電功率不覆寫已確認讀數", %{handler: handler} do
      start_session!()

      field(handler, "VehicleSpeed", "30")
      field(handler, "RatedRange", "215")
      field(handler, "ACChargingPower", "5")
      assert_receive {:stream, %Data{speed: 30, range: 215, power: -5}}

      field(handler, "VehicleSpeed", "700")
      field(handler, "RatedRange", ~s("7000"))
      field(handler, "ACChargingPower", "40000")
      refute_receive {:stream, _}, 80

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{speed: 30, range: 215, power: -5, soc: 80}}
    end

    test "無法解析、超出範圍的值與不支援的欄位不產生輸出也不覆寫快取", %{handler: handler} do
      session = start_session!()

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{soc: 80}}

      for json <- [~s("abc"), ~s("1e999"), "1e999", "101", "-1", "true", "{}", "[1]", "{not json"] do
        field(handler, "Soc", json)
      end

      field(handler, "NoSuchSignal", "1")
      field(handler, "VehicleSpeed", ~s("12abc"))

      refute_receive {:stream, _}, 80
      assert Process.alive?(session)

      field(handler, "VehicleSpeed", "1")
      assert_receive {:stream, %Data{soc: 80, speed: 1}}
    end
  end

  describe "Location" do
    test "座標物件轉成 est_lat／est_lng，相容數字字串，緯經度邊界值有效", %{handler: handler} do
      start_session!()

      field(handler, "Location", ~s({"latitude": 25.033, "longitude": 121.5654}))
      assert_receive {:stream, %Data{est_lat: 25.033, est_lng: 121.5654}}

      field(handler, "Location", ~s({"latitude": "-25.5", "longitude": "-121.25"}))
      assert_receive {:stream, %Data{est_lat: -25.5, est_lng: -121.25}}

      for {lat, lng} <- [{90, 180}, {-90, -180}, {90.0, 0}, {0, -180.0}] do
        field(handler, "Location", ~s({"latitude": #{lat}, "longitude": #{lng}}))
        assert_receive {:stream, %Data{est_lat: est_lat, est_lng: est_lng}}
        assert {est_lat, est_lng} == {lat * 1.0, lng * 1.0}
      end
    end

    test "超過緯經度鄰值界線、缺欄位或型別錯誤的座標被丟棄，保留前一個有效座標", %{
      handler: handler
    } do
      start_session!()

      field(handler, "Location", ~s({"latitude": 25.0, "longitude": 121.0}))
      assert_receive {:stream, %Data{est_lat: 25.0, est_lng: 121.0}}

      invalid = [
        ~s({"latitude": 90.0001, "longitude": 0}),
        ~s({"latitude": -90.0001, "longitude": 0}),
        ~s({"latitude": 0, "longitude": 180.0001}),
        ~s({"latitude": 0, "longitude": -180.0001}),
        ~s({"latitude": 25.0}),
        ~s({"latitude": 25.0, "longitude": null}),
        ~s({"latitude": "abc", "longitude": 121.0}),
        ~s({"latitude": true, "longitude": 121.0}),
        ~s(25.0),
        ~s("25.0,121.0"),
        ~s([25.0, 121.0])
      ]

      for json <- invalid, do: field(handler, "Location", json)

      refute_receive {:stream, _}, 80

      field(handler, "VehicleSpeed", "0")
      assert_receive {:stream, %Data{est_lat: 25.0, est_lng: 121.0, speed: 0}}
    end

    test "null 與 invalid 標記清除座標", %{handler: handler} do
      start_session!()

      field(handler, "Location", ~s({"latitude": 25.0, "longitude": 121.0}))
      assert_receive {:stream, %Data{est_lat: 25.0, est_lng: 121.0}}

      field(handler, "Location", "null")
      assert_receive {:stream, %Data{est_lat: nil, est_lng: nil}}

      field(handler, "Location", ~s({"latitude": 26.0, "longitude": 122.0}))
      assert_receive {:stream, %Data{est_lat: 26.0, est_lng: 122.0}}

      field(handler, "Location", ~s({"invalid": true}))
      assert_receive {:stream, %Data{est_lat: nil, est_lng: nil}}
    end
  end

  describe "Gear" do
    test "列舉字串正規化為 D／R／N／P，其餘與 null 為 nil", %{handler: handler} do
      start_session!()

      cases = [
        {~s("ShiftStateD"), "D"},
        {~s("D"), "D"},
        {~s("ShiftStateR"), "R"},
        {~s("R"), "R"},
        {~s("ShiftStateN"), "N"},
        {~s("N"), "N"},
        {~s("ShiftStateP"), "P"},
        {~s("P"), "P"},
        {~s("ShiftStateSNA"), nil},
        {~s("ShiftStateInvalid"), nil},
        {~s("garbage"), nil},
        {~s(""), nil},
        {"1", nil},
        {"null", nil}
      ]

      for {json, expected} <- cases do
        # 先切到 D，確認 nil 結果確實來自這一筆輸入，而不是沿用前一個值。
        field(handler, "Gear", ~s("D"))
        assert_receive {:stream, %Data{shift_state: "D"}}

        field(handler, "Gear", json)
        assert_receive {:stream, %Data{shift_state: shift_state}}
        assert shift_state == expected, "Gear #{json} 應為 #{inspect(expected)}"
      end
    end
  end

  describe "功率" do
    test "PackVoltage × PackCurrent ÷ 1000 為 kW，放電為正、回充為負", %{handler: handler} do
      start_session!()

      field(handler, "PackVoltage", "400")
      field(handler, "PackCurrent", "100")
      assert_receive {:stream, %Data{power: 40}}

      field(handler, "PackVoltage", ~s("355.2"))
      field(handler, "PackCurrent", ~s("-30.5"))
      assert_receive {:stream, %Data{power: -11}}
    end

    test "不合理的電壓與電流不覆寫上一筆有效功率", %{handler: handler} do
      start_session!()

      field(handler, "PackVoltage", "400")
      field(handler, "PackCurrent", "50")
      assert_receive {:stream, %Data{power: 20}}

      field(handler, "PackVoltage", "2000000")
      field(handler, "PackCurrent", ~s("-2000000"))
      refute_receive {:stream, _}, 80

      field(handler, "VehicleSpeed", "30")
      assert_receive {:stream, %Data{speed: 30, power: 20}}
    end

    test "只有電壓或電流其一時沒有功率；null 清除後也沒有", %{handler: handler} do
      start_session!()

      field(handler, "PackVoltage", "400")
      assert_receive {:stream, %Data{power: nil}}

      field(handler, "PackCurrent", "50")
      assert_receive {:stream, %Data{power: 20}}

      field(handler, "PackCurrent", "null")
      assert_receive {:stream, %Data{power: nil}}
    end

    test "充電功率大於 0 時，不論電流符號一律輸出為負的功率", %{handler: handler} do
      start_session!()

      field(handler, "ACChargingPower", "7.2")
      field(handler, "PackVoltage", "380")
      field(handler, "PackCurrent", "19")
      assert_receive {:stream, %Data{power: -7}}

      field(handler, "PackCurrent", "-19")
      assert_receive {:stream, %Data{power: -7}}

      field(handler, "ACChargingPower", "0")
      field(handler, "DCChargingPower", ~s("120.4"))
      field(handler, "PackVoltage", "400")
      field(handler, "PackCurrent", "-290")
      assert_receive {:stream, %Data{power: -116}}
    end

    test "沒有電壓電流時，充電功率本身即為負功率", %{handler: handler} do
      start_session!()

      field(handler, "DCChargingPower", "50")
      assert_receive {:stream, %Data{power: -50}}
    end

    test "充電功率為 0 或 null 時維持電池功率", %{handler: handler} do
      start_session!()

      field(handler, "PackVoltage", "400")
      field(handler, "PackCurrent", "50")
      field(handler, "ACChargingPower", "0")
      field(handler, "DCChargingPower", "null")

      assert_receive {:stream, %Data{power: 20}}
    end

    test "行駛檔位時忽略過期的充電功率", %{handler: handler} do
      start_session!()

      field(handler, "ACChargingPower", "7.2")
      field(handler, "Gear", ~s("ShiftStateD"))
      field(handler, "PackVoltage", "400")
      field(handler, "PackCurrent", "25")

      assert_receive {:stream, %Data{shift_state: "D", power: 10}}
    end
  end

  describe "connectivity" do
    test "DISCONNECTED 經去抖後回呼 :vehicle_offline", %{handler: handler} do
      start_session!(offline_debounce_ms: 60)

      connectivity(handler, connected("c1"))
      connectivity(handler, disconnected("c1"))

      refute_receive {:stream, :vehicle_offline}, 30
      assert_receive {:stream, :vehicle_offline}
    end

    test "去抖期間重新 CONNECTED 會取消離線", %{handler: handler} do
      start_session!(offline_debounce_ms: 60)

      connectivity(handler, connected("c1"))
      connectivity(handler, disconnected("c1"))
      connectivity(handler, connected("c2"))

      refute_receive {:stream, :vehicle_offline}, 150
    end

    test "舊連線 ID 的 DISCONNECTED 不覆寫新的連線狀態", %{handler: handler} do
      start_session!(offline_debounce_ms: 30)

      connectivity(handler, connected("c1"))
      connectivity(handler, connected("c2"))
      connectivity(handler, disconnected("c1"))

      refute_receive {:stream, :vehicle_offline}, 120

      connectivity(handler, disconnected("c2"))
      assert_receive {:stream, :vehicle_offline}
    end

    test "沒有先收到 CONNECTED 時，DISCONNECTED 仍會離線", %{handler: handler} do
      start_session!(offline_debounce_ms: 30)

      connectivity(handler, disconnected("c1"))

      assert_receive {:stream, :vehicle_offline}
    end

    test "離線只通知一次並清空快取，之後收到資料可再次離線", %{handler: handler} do
      start_session!(offline_debounce_ms: 30)

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{soc: 80}}

      connectivity(handler, connected("c1"))
      connectivity(handler, disconnected("c1"))
      assert_receive {:stream, :vehicle_offline}

      connectivity(handler, disconnected("c1"))
      refute_receive {:stream, :vehicle_offline}, 100

      field(handler, "VehicleSpeed", "5")
      assert_receive {:stream, %Data{soc: nil, speed: 5}}

      connectivity(handler, disconnected("c2"))
      assert_receive {:stream, :vehicle_offline}
    end
  end

  describe "長時間靜默" do
    test "曾收到資料後靜默超過期限，只回呼一次 :inactive 並清空快取", %{handler: handler} do
      start_session!(inactive_after_ms: 60)

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{soc: 80}}

      assert_receive {:stream, :inactive}, 300
      refute_receive {:stream, :inactive}, 150

      field(handler, "VehicleSpeed", "5")
      assert_receive {:stream, %Data{soc: nil, speed: 5}}
      assert_receive {:stream, :inactive}, 300
    end

    test "持續收到資料時不會回呼 :inactive", %{handler: handler} do
      start_session!(inactive_after_ms: 80)

      for speed <- 1..8 do
        field(handler, "VehicleSpeed", "#{speed}")
        Process.sleep(25)
      end

      refute_receive {:stream, :inactive}, 0
    end

    test "從未收到資料，或只收到被丟棄的值時不回呼 :inactive", %{handler: handler} do
      start_session!(inactive_after_ms: 40)

      field(handler, "Soc", "101")
      field(handler, "NoSuchSignal", "1")

      refute_receive {:stream, _}, 150
    end

    test "離線後不再補送 :inactive", %{handler: handler} do
      start_session!(inactive_after_ms: 120, offline_debounce_ms: 20)

      field(handler, "Soc", "80")
      assert_receive {:stream, %Data{soc: 80}}

      connectivity(handler, disconnected("c1"))
      assert_receive {:stream, :vehicle_offline}

      refute_receive {:stream, :inactive}, 250
    end
  end

  describe "生命週期" do
    test "預設聚合視窗落在 250 到 500 毫秒之間", %{handler: handler} do
      me = self()
      {:ok, _pid} = Session.start_link(vin: @vin, receiver: &send(me, {:stream, &1}))

      field(handler, "VehicleSpeed", "65")

      refute_receive {:stream, _}, 200
      assert_receive {:stream, %Data{speed: 65}}, 300
    end

    test "disconnect/1 為非同步，結束 Session 並釋放 VIN 登記", %{handler: handler} do
      pid = start_session!()
      ref = Process.monitor(pid)

      assert :ok = Session.disconnect(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      field(handler, "VehicleSpeed", "65")
      refute_receive {:stream, _}, 60

      # 釋放後同一 VIN 可以重新啟動並接收訊號。
      TestHelper.eventually(fn -> assert {:ok, _pid} = start_session([]) end,
        delay: 10,
        attempts: 50
      )

      field(handler, "VehicleSpeed", "35")
      assert_receive {:stream, %Data{speed: 35}}
    end

    test "disconnect/1 不會等待回覆，receiver 就是呼叫者本身時也不會卡住" do
      me = self()
      {:ok, pid} = Session.start_link(vin: @vin, receiver: &send(me, &1), window_ms: @window_ms)

      {time, :ok} = :timer.tc(fn -> Session.disconnect(pid) end)

      assert time < 100_000
    end

    test "同一 VIN 重複啟動回傳 already_started，原本的 Session 不受影響", %{handler: handler} do
      pid = start_session!()

      me = self()

      assert {:error, {:already_started, ^pid}} =
               Session.start_link(vin: @vin, receiver: &send(me, {:duplicate, &1}))

      field(handler, "VehicleSpeed", "7")
      assert_receive {:stream, %Data{speed: 7}}
      refute_receive {:duplicate, _}, 0
    end

    test "啟動者結束後 Session 隨之結束並釋放登記，避免舊 receiver 繼續收資料" do
      me = self()

      owner =
        spawn(fn ->
          {:ok, session} =
            Session.start_link(
              vin: @vin,
              receiver: &send(me, {:stream, &1}),
              window_ms: @window_ms
            )

          send(me, {:session, session})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:session, session}
      ref = Process.monitor(session)
      send(owner, :stop)

      assert_receive {:DOWN, ^ref, :process, ^session, :normal}

      TestHelper.eventually(fn -> assert {:ok, _pid} = start_session([]) end,
        delay: 10,
        attempts: 50
      )
    end
  end

  describe "Registry 派送" do
    test "只派送給已登記的 VIN，不為不明 VIN 建立程序", %{handler: handler} do
      start_session!()

      unknown = "5YJ3E1EA7KF999999"
      field(handler, "VehicleSpeed", "65", unknown)
      connectivity(handler, ~s({"ConnectionId": "c1", "Status": "DISCONNECTED"}), unknown)
      refute_receive {:stream, _}, 60

      # 不明 VIN 尚無 Session；明確啟動後仍能收到該 VIN 的訊號。
      assert {:ok, _pid} = start_session(vin: unknown)
      field(handler, "VehicleSpeed", "25", unknown)
      assert_receive {:stream, %Data{speed: 25}}
    end

    test "每台車只收到自己 VIN 的欄位", %{handler: handler} do
      other_vin = "5YJ3E1EA7KF000002"
      me = self()

      start_session!()

      {:ok, _} =
        Session.start_link(
          vin: other_vin,
          receiver: &send(me, {:other, &1}),
          window_ms: @window_ms
        )

      field(handler, "VehicleSpeed", "10")
      field(handler, "VehicleSpeed", "20", other_vin)

      assert_receive {:stream, %Data{speed: 10}}
      assert_receive {:other, %Data{speed: 20}}
      refute_receive {:stream, _}, 60
      refute_receive {:other, _}, 0
    end

    test "errors、不符的 topic 與異常負載一律丟棄且不影響 Session", %{handler: handler} do
      session = start_session!()
      body = ~s({"Body": "boom", "Tags": {}, "CreatedAt": "2026-05-01T12:00:00Z"})
      oversized = "65" <> String.duplicate(" ", 20_000)

      messages = [
        {["telemetry", @vin, "errors", "SomeError"], body},
        {["other", @vin, "v", "VehicleSpeed"], "65"},
        {["telemetry", @vin, "v"], "65"},
        {["telemetry", @vin, "v", "VehicleSpeed", "extra"], "65"},
        {["telemetry", @vin], "65"},
        {["telemetry"], "65"},
        {[], "65"},
        {["telemetry", @vin, "v", "VehicleSpeed"], nil},
        {["telemetry", @vin, "v", "VehicleSpeed"], oversized},
        {["telemetry", @vin, "connectivity"], "not json"},
        {["telemetry", @vin, "connectivity"], ~s({"Status": "UNKNOWN"})}
      ]

      for {topic, payload} <- messages do
        assert {:ok, ^handler} = MqttHandler.handle_message(topic, payload, handler)
      end

      refute_receive _, 80
      assert Process.alive?(session)
    end

    test "topic_base 可含多層路徑", %{handler: _handler} do
      {:ok, handler} = MqttHandler.init(topic_base: "site/a/telemetry")
      start_session!()

      assert {:ok, ^handler} =
               MqttHandler.handle_message(["telemetry", @vin, "v", "VehicleSpeed"], "1", handler)

      refute_receive {:stream, _}, 60

      assert {:ok, ^handler} =
               MqttHandler.handle_message(
                 ["site", "a", "telemetry", @vin, "v", "VehicleSpeed"],
                 "2",
                 handler
               )

      assert_receive {:stream, %Data{speed: 2}}
    end
  end

  ## Helpers

  defp start_session!(opts \\ []) do
    {:ok, pid} = start_session(opts)
    pid
  end

  defp start_session(opts) do
    me = self()
    options = [vin: @vin, receiver: &send(me, {:stream, &1}), window_ms: @window_ms]
    Session.start_link(Keyword.merge(options, opts))
  end

  defp field(handler, name, json, vin \\ @vin) do
    {:ok, _state} = MqttHandler.handle_message(["telemetry", vin, "v", name], json, handler)
    :ok
  end

  defp connected(id), do: connectivity_json(id, "CONNECTED")
  defp disconnected(id), do: connectivity_json(id, "DISCONNECTED")

  defp connectivity_json(id, status) do
    ~s({"ConnectionId": "#{id}", "Status": "#{status}", "CreatedAt": "2026-05-01T12:00:00Z"})
  end

  defp connectivity(handler, json, vin \\ @vin) do
    {:ok, _state} = MqttHandler.handle_message(["telemetry", vin, "connectivity"], json, handler)
    :ok
  end
end
