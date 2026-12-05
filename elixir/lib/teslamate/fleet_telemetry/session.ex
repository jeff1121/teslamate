defmodule TeslaMate.FleetTelemetry.Session do
  @moduledoc """
  單一車輛（VIN）的 Fleet Telemetry 接收與聚合程序。

  對呼叫者的契約與舊版串流相容：`start_link(vin: vin, receiver: fun)` 與 `disconnect/1`。
  `receiver` 會在 Session 程序內被呼叫，收到：

    * `%TeslaApi.Stream.Data{}`：短聚合視窗內收到的逐欄位更新，合成最近的車輛狀態。
    * `:vehicle_offline`：連線事件 `DISCONNECTED` 經去抖後仍未恢復。
    * `:inactive`：曾收到資料，之後長時間沒有任何欄位到達。

  Session 以 `Registry` 依 VIN 登記（`registry_spec/0`），`deliver/2` 只會派送給已登記的 VIN，
  絕不為不明 VIN 建立程序。啟動 Session 的程序結束時，Session 也會結束並釋放登記，
  避免舊的 receiver 繼續收到資料。

  ## 選項

    * `:vin`（必填）與 `:receiver`（必填，1 元函式）。
    * `:window_ms`：聚合視窗，預設 300 毫秒。
    * `:offline_debounce_ms`：`DISCONNECTED` 轉成 `:vehicle_offline` 的去抖時間，預設 5 秒。
    * `:inactive_after_ms`：最後一筆欄位更新後多久視為靜默，預設 150 秒。
    * `:clock`：回傳 `DateTime` 的 0 元函式，用來標記輸出幀的時間，預設 `DateTime.utc_now/0`。

  Session 不記錄任何原始負載、VIN 或帳密：無法辨識的訊息直接忽略（不記錄內容），
  崩潰報告與 `:sys.get_status/1` 經 `format_status/1` 遮蔽欄位值與原始訊息。
  Registry 尚未啟動時，`start_link/1` 回傳固定的 `{:error, :telemetry_unavailable}`，不拋例外。
  """

  use GenServer

  alias TeslaMate.FleetTelemetry.Signals

  @registry TeslaMate.FleetTelemetry.Registry

  @default_window_ms 300
  @default_offline_debounce_ms :timer.seconds(5)
  @default_inactive_after_ms :timer.seconds(150)

  defmodule State do
    @moduledoc false
    defstruct [
      :receiver,
      :clock,
      :window_ms,
      :offline_debounce_ms,
      :inactive_after_ms,
      :connection_id,
      :owner_ref,
      fields: %{},
      link: :unknown,
      flush_timer: nil,
      offline_timer: nil,
      inactive_timer: nil
    ]
  end

  defmodule Name do
    @moduledoc false
    # 程序名稱：Registry 的鍵仍是 VIN，但崩潰報告與狀態檢視印出的程序名稱不含 VIN。
    # 同時是 `{:via, Name, name}` 的 via 模組，全部委派給 `Registry`。
    @enforce_keys [:registry, :vin]
    defstruct [:registry, :vin]

    def register_name(%__MODULE__{registry: registry, vin: vin}, pid),
      do: Registry.register_name({registry, vin}, pid)

    def unregister_name(%__MODULE__{registry: registry, vin: vin}),
      do: Registry.unregister_name({registry, vin})

    def whereis_name(%__MODULE__{registry: registry, vin: vin}),
      do: Registry.whereis_name({registry, vin})

    def send(%__MODULE__{registry: registry, vin: vin}, message),
      do: Registry.send({registry, vin}, message)

    defimpl Inspect do
      def inspect(_name, _opts), do: "#Session.Name<redacted>"
    end
  end

  @doc "Session 專用 `Registry` 的 child spec，由監督樹先於 Session 啟動。"
  def registry_spec, do: {Registry, keys: :unique, name: @registry}

  @doc """
  啟動 VIN 的 Session 並連結呼叫者；同一 VIN 已有 Session 時回傳 `{:error, {:already_started, pid}}`，
  Registry 尚未啟動（遙測子系統不可用）時回傳 `{:error, :telemetry_unavailable}`。
  """
  def start_link(opts) do
    vin = Keyword.fetch!(opts, :vin)
    opts = Keyword.put(opts, :owner, self())

    name = {:via, Name, %Name{registry: @registry, vin: vin}}

    GenServer.start_link(__MODULE__, opts, name: name)
  rescue
    # 只包住啟動本身：Registry 不存在時，名稱檢查在呼叫者內拋出 ArgumentError。
    ArgumentError -> {:error, :telemetry_unavailable}
  end

  @doc "非同步結束 Session 並釋放 Registry 登記。"
  def disconnect(pid), do: GenServer.cast(pid, :disconnect)

  @doc """
  把 MQTT 訊息交給已登記 VIN 的 Session：

    * `{:field, field_name, json_payload}`
    * `{:connectivity, json_payload}`

  VIN 已登記回傳 `:ok`；未登記（或 Registry 尚未啟動）回傳 `:unknown_vin`，不會建立任何程序。
  """
  def deliver(vin, {:field, field, payload} = message)
      when is_binary(vin) and is_binary(field) and is_binary(payload),
      do: cast_registered(vin, message)

  def deliver(vin, {:connectivity, payload} = message)
      when is_binary(vin) and is_binary(payload),
      do: cast_registered(vin, message)

  defp cast_registered(vin, message) do
    case Registry.lookup(@registry, vin) do
      [{pid, _value}] -> GenServer.cast(pid, message)
      [] -> :unknown_vin
    end
  rescue
    # Registry 尚未啟動時，丟棄訊息而不是讓 MQTT 連線程序崩潰。
    ArgumentError -> :unknown_vin
  end

  ## GenServer

  @impl true
  def init(opts) do
    owner_ref = Process.monitor(Keyword.fetch!(opts, :owner))

    {:ok,
     %State{
       owner_ref: owner_ref,
       receiver: Keyword.fetch!(opts, :receiver),
       clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
       window_ms: Keyword.get(opts, :window_ms, @default_window_ms),
       offline_debounce_ms: Keyword.get(opts, :offline_debounce_ms, @default_offline_debounce_ms),
       inactive_after_ms: Keyword.get(opts, :inactive_after_ms, @default_inactive_after_ms)
     }}
  end

  @impl true
  def handle_cast(:disconnect, %State{} = state), do: {:stop, :normal, state}

  def handle_cast({:field, field, payload}, %State{} = state) do
    with {:ok, json} <- Jason.decode(payload),
         {:ok, key, value} <- Signals.decode(field, json) do
      {:noreply, state |> put_field(key, value) |> schedule_flush() |> restart_inactive_timer()}
    else
      # 不支援的欄位或異常的值：丟棄，不改變快取，也不算車輛仍有回應。
      _ignored_or_discarded -> {:noreply, state}
    end
  end

  def handle_cast({:connectivity, payload}, %State{} = state) do
    case Jason.decode(payload) do
      {:ok, %{"Status" => status} = event} ->
        {:noreply, connectivity(normalize_status(status), connection_id(event), state)}

      _other ->
        {:noreply, state}
    end
  end

  # 無法辨識的 cast：忽略，且不記錄內容。
  def handle_cast(_unknown, %State{} = state), do: {:noreply, state}

  @impl true
  def handle_info({:timeout, ref, :flush}, %State{flush_timer: ref} = state) do
    time = DateTime.truncate(state.clock.(), :millisecond)
    state.receiver.(Signals.stream_data(state.fields, time))

    {:noreply, %State{state | flush_timer: nil}}
  end

  def handle_info({:timeout, ref, :offline}, %State{offline_timer: ref} = state) do
    state = reset_signals(%State{state | offline_timer: nil, link: :down, connection_id: nil})
    state.receiver.(:vehicle_offline)

    {:noreply, state}
  end

  def handle_info({:timeout, ref, :inactive}, %State{inactive_timer: ref} = state) do
    state = reset_signals(%State{state | inactive_timer: nil})
    state.receiver.(:inactive)

    {:noreply, state}
  end

  # 啟動者結束：Session 一併結束，Registry 隨之釋放。
  def handle_info({:DOWN, ref, :process, _owner, _reason}, %State{owner_ref: ref} = state),
    do: {:stop, :normal, state}

  # 已取消或已被取代的計時器訊息。
  def handle_info({:timeout, _stale_ref, _name}, %State{} = state), do: {:noreply, state}

  # 其他無法辨識的訊息（包含不相干的 :DOWN）：忽略，且不記錄內容。
  def handle_info(_unknown, %State{} = state), do: {:noreply, state}

  # 崩潰報告與 :sys.get_status/1 只能看到不含欄位值、VIN 與原始訊息的摘要。
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %State{} = state} ->
        {:state, %{link: state.link, fields: map_size(state.fields)}}

      {:state, _other} ->
        {:state, :redacted}

      {:message, message} ->
        {:message, redact_message(message)}

      {:log, _events} ->
        {:log, []}

      other ->
        other
    end)
  end

  defp redact_message({:"$gen_cast", :disconnect} = message), do: message
  defp redact_message({:timeout, _ref, name} = message) when is_atom(name), do: message
  defp redact_message(_message), do: :redacted

  ## 連線事件

  defp connectivity("CONNECTED", id, %State{} = state) do
    cancel_timer(state.offline_timer)
    %State{state | link: :up, connection_id: id, offline_timer: nil}
  end

  defp connectivity("DISCONNECTED", id, %State{} = state) do
    cond do
      # 已經回報離線；重複的事件不再通知。
      state.link == :down -> state
      # 舊連線的事件，不能覆寫較新的連線。
      stale?(state.connection_id, id) -> state
      # 去抖計時器已啟動，讓它照原計畫到期。
      state.offline_timer != nil -> state
      true -> %State{state | offline_timer: start_timer(state.offline_debounce_ms, :offline)}
    end
  end

  defp connectivity(_unknown_status, _id, %State{} = state), do: state

  # 官方 v0.10.2 送大寫，文件範例是小寫：兩者都接受（只比對字串，不建立 atom）。
  defp normalize_status(status) when is_binary(status), do: String.upcase(status)
  defp normalize_status(status), do: status

  defp connection_id(%{"ConnectionId" => id}) when is_binary(id), do: id
  defp connection_id(_event), do: nil

  defp stale?(current, id), do: is_binary(current) and is_binary(id) and current != id

  ## 欄位快取與計時器

  defp put_field(%State{fields: fields} = state, key, value) do
    # 收到資料表示車輛仍在回報，之後的 DISCONNECTED 必須能再次觸發離線。
    link = if state.link == :down, do: :unknown, else: state.link

    %State{state | fields: fields |> drop_stale(key, value) |> Map.put(key, value), link: link}
  end

  # 行駛檔位（D／R／N）不可能充電：快取的充電功率隨即作廢，
  # 否則換回 P 檔時，行駛前遺留的充電功率會被當成正在充電。
  defp drop_stale(fields, :gear, gear) when gear in ["D", "R", "N"],
    do: Map.drop(fields, [:ac_power, :dc_power])

  defp drop_stale(fields, _key, _value), do: fields

  defp schedule_flush(%State{flush_timer: nil} = state),
    do: %State{state | flush_timer: start_timer(state.window_ms, :flush)}

  defp schedule_flush(%State{} = state), do: state

  defp restart_inactive_timer(%State{} = state) do
    cancel_timer(state.inactive_timer)
    %State{state | inactive_timer: start_timer(state.inactive_after_ms, :inactive)}
  end

  # 離線或靜默之後，舊欄位不可再混進下一次的輸出。
  defp reset_signals(%State{} = state) do
    cancel_timer(state.flush_timer)
    cancel_timer(state.inactive_timer)

    %State{state | fields: %{}, flush_timer: nil, inactive_timer: nil}
  end

  defp start_timer(ms, name), do: :erlang.start_timer(ms, self(), name)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref) when is_reference(ref), do: :erlang.cancel_timer(ref)
end
