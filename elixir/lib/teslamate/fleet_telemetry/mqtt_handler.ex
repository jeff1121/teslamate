defmodule TeslaMate.FleetTelemetry.MqttHandler do
  @moduledoc """
  Fleet Telemetry 訂閱連線的 `Tortoise311.Handler`。

  只負責把已分割的 topic 對應到車輛 VIN，再交給 `TeslaMate.FleetTelemetry.Session`；
  不為未登記的 VIN 開程序，也不記錄任何原始訊息。`handle_message/3` 在 MQTT 連線程序內
  執行，所以這裡不解碼 JSON，解碼由各車的 `Session` 負責。

  處理的 topic（`<base>` 為 `FLEET_TELEMETRY_TOPIC_BASE`）：

    * `<base>/<VIN>/v/<Field>`：單一訊號的 JSON 值。
    * `<base>/<VIN>/connectivity`：連線事件。

  保留 `<base>/<VIN>/errors/<Name>` 訂閱，但不需要其中的內容來記錄車況，
  因此不轉送或記錄其負載。其他不符的 topic 亦一律丟棄。
  """

  use Tortoise311.Handler

  alias TeslaMate.FleetTelemetry.Session

  @registry TeslaMate.FleetTelemetry.Registry
  @broker_key :broker

  # 單筆訊號只有數字、字串或座標物件；超過此大小的負載直接丟棄。
  @max_payload_bytes 16_384

  @doc false
  def connected? do
    case Registry.lookup(@registry, @broker_key) do
      [{pid, nil}] -> Process.alive?(pid)
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @impl true
  def init(args) do
    base =
      args
      |> Keyword.get(:topic_base, "telemetry")
      |> String.split("/")

    {:ok, %{base: base, track_connection?: Keyword.get(args, :track_connection, false)}}
  end

  @impl true
  def connection(:up, %{track_connection?: true} = state) do
    # 登記隨 MQTT controller 退出而清除，異常終止也不會留下已連線狀態。
    _ = Registry.register(@registry, @broker_key, nil)
    {:ok, state}
  end

  def connection(status, %{track_connection?: true} = state)
      when status in [:down, :terminating, :terminated] do
    Registry.unregister(@registry, @broker_key)
    {:ok, state}
  end

  def connection(_status, state), do: {:ok, state}

  @impl true
  def handle_message(topic, payload, %{base: base} = state)
      when is_list(topic) and is_binary(payload) and byte_size(payload) <= @max_payload_bytes do
    case drop_base(topic, base) do
      [vin, "v", field] -> Session.deliver(vin, {:field, field, payload})
      [vin, "connectivity"] -> Session.deliver(vin, {:connectivity, payload})
      _other -> :dropped
    end

    {:ok, state}
  end

  def handle_message(_topic, _payload, state), do: {:ok, state}

  defp drop_base([segment | topic], [segment | base]), do: drop_base(topic, base)
  defp drop_base(topic, []), do: topic
  defp drop_base(_topic, _base), do: :mismatch
end
