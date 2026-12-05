defmodule TeslaMate.FleetTelemetry.SessionTest do
  # 只經由 Epic 的原始接縫 `MqttHandler.handle_message/3` 餵入 raw payload，
  # 以合成接收者觀察外部可見的結果（輸出幀、日誌）。全部使用合成資料。
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias TeslaApi.Stream.Data
  alias TeslaMate.FleetTelemetry.{MqttHandler, Session}

  @vin "5YJ3E1EA7KF000002"
  @window_ms 20

  setup do
    start_supervised!(Session.registry_spec())
    {:ok, handler} = MqttHandler.init(topic_base: "telemetry")

    %{handler: handler}
  end

  test "接收者在 Session 內崩潰時，外部日誌不含欄位值與 VIN", %{handler: handler} do
    Process.flag(:trap_exit, true)

    log =
      capture_log(fn ->
        {:ok, pid} =
          Session.start_link(
            vin: @vin,
            receiver: fn _frame -> raise "receiver boom" end,
            window_ms: @window_ms
          )

        field(handler, "Odometer", ~s("98765.4321"))
        assert_receive {:EXIT, ^pid, {%RuntimeError{message: "receiver boom"}, _stack}}
      end)

    # 崩潰確實被記錄，但看不到欄位值或 VIN。
    assert log =~ "receiver boom"
    refute log =~ "98765"
    refute log =~ @vin
  end

  describe "行駛前遺留的充電功率" do
    setup do
      start_session!()
    end

    test "行駛檔位作廢快取的充電功率，換回 P 檔不會被當成正在充電", %{handler: handler} do
      field(handler, "ACChargingPower", "11.0")
      assert_receive {:stream, %Data{power: -11, shift_state: nil}}

      field(handler, "Gear", ~s("ShiftStateD"))
      assert_receive {:stream, %Data{power: nil, shift_state: "D"}}

      field(handler, "Gear", ~s("ShiftStateP"))
      assert_receive {:stream, %Data{power: nil, shift_state: "P"}}
    end

    test "停車後新的充電功率照常輸出，不被舊值蓋過", %{handler: handler} do
      field(handler, "DCChargingPower", "50.0")
      assert_receive {:stream, %Data{power: -50}}

      field(handler, "Gear", ~s("ShiftStateR"))
      assert_receive {:stream, %Data{power: nil, shift_state: "R"}}

      field(handler, "Gear", ~s("ShiftStateP"))
      field(handler, "ACChargingPower", "7.0")
      assert_receive {:stream, %Data{power: -7, shift_state: "P"}}
    end
  end

  describe "連線狀態的大小寫" do
    setup do
      start_session!(offline_debounce_ms: 30)
    end

    test "官方的大寫與文件範例的小寫 DISCONNECTED 都會去抖後回報離線", %{handler: handler} do
      for status <- ["DISCONNECTED", "disconnected"] do
        field(handler, "VehicleSpeed", "1")
        assert_receive {:stream, %Data{speed: 1}}

        connectivity(handler, "c1", "CONNECTED")
        connectivity(handler, "c1", status)
        assert_receive {:stream, :vehicle_offline}, 500
      end
    end

    test "小寫 connected 同樣取消離線去抖", %{handler: handler} do
      connectivity(handler, "c1", "DISCONNECTED")
      connectivity(handler, "c2", "connected")

      refute_receive {:stream, :vehicle_offline}, 120
    end
  end

  defp start_session!(opts \\ []) do
    me = self()

    opts =
      Keyword.merge(
        [vin: @vin, receiver: &send(me, {:stream, &1}), window_ms: @window_ms],
        opts
      )

    {:ok, _pid} = Session.start_link(opts)
    {:ok, handler} = MqttHandler.init(topic_base: "telemetry")

    %{handler: handler}
  end

  defp field(handler, name, json) do
    {:ok, _state} = MqttHandler.handle_message(["telemetry", @vin, "v", name], json, handler)
    :ok
  end

  defp connectivity(handler, id, status) do
    json =
      ~s({"ConnectionId": "#{id}", "Status": "#{status}", "CreatedAt": "2026-05-01T12:00:00Z"})

    {:ok, _state} = MqttHandler.handle_message(["telemetry", @vin, "connectivity"], json, handler)
    :ok
  end
end
