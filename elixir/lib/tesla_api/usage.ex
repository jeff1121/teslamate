defmodule TeslaApi.Usage do
  @moduledoc "彙整 Fleet 請求用量與最後一次可辨識的限流資訊，不保留請求內容或車輛識別碼。"
  use GenServer

  require Logger

  @endpoints [:vehicles, :vehicle, :vehicle_data, :refresh]
  @empty %{counts: %{}, rate_limits: %{}}
  @report_interval :timer.minutes(15)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "讀取自程序啟動以來的端點計數及最近可辨識的限流值。"
  def snapshot do
    case Process.whereis(__MODULE__) do
      nil -> @empty
      pid -> GenServer.call(pid, :snapshot)
    end
  catch
    :exit, _reason -> @empty
  end

  @doc false
  def observe(result, endpoint) when endpoint in @endpoints do
    if pid = Process.whereis(__MODULE__) do
      {status, limits} = observation(result)
      GenServer.cast(pid, {:observe, endpoint, status, limits})
    end

    result
  end

  @impl true
  def init(:ok) do
    schedule_report()
    {:ok, @empty}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, state, state}

  @impl true
  def handle_cast(
        {:observe, endpoint, status, limits},
        %{counts: counts, rate_limits: rate_limits} = state
      ) do
    counts = Map.update(counts, {endpoint, status}, 1, &(&1 + 1))

    rate_limits =
      if map_size(limits) > 0, do: Map.put(rate_limits, endpoint, limits), else: rate_limits

    {:noreply, %{state | counts: counts, rate_limits: rate_limits}}
  end

  @impl true
  def handle_info(:report, %{counts: counts, rate_limits: limits} = state) do
    if map_size(counts) > 0 do
      Logger.info("Fleet API 請求摘要：#{inspect(counts)}；限流：#{inspect(limits)}")
    end

    schedule_report()
    {:noreply, state}
  end

  defp schedule_report, do: Process.send_after(self(), :report, @report_interval)

  defp observation({:ok, %Tesla.Env{status: status, headers: headers}}) do
    {status_class(status), rate_limits(headers)}
  end

  defp observation(_result), do: {:transport_error, %{}}

  defp status_class(status) when status in 200..299, do: :success
  defp status_class(status) when status in 300..399, do: :redirect
  defp status_class(status) when status in 400..499, do: :client_error
  defp status_class(status) when status in 500..599, do: :server_error
  defp status_class(_status), do: :other

  # 只保留已知標頭的安全數字；不保存任意 bucket 名稱或同一回應的其他欄位。
  defp rate_limits(headers) do
    Enum.reduce(headers, %{}, fn
      {name, value}, acc when is_binary(name) and is_binary(value) and byte_size(value) <= 20 ->
        with true <- String.valid?(name) and String.valid?(value),
             kind when not is_nil(kind) <- rate_kind(String.downcase(name)),
             {number, ""} when number >= 0 <- Integer.parse(String.trim(value)) do
          Map.update(acc, kind, number, &stricter_limit(kind, number, &1))
        else
          _ -> acc
        end

      _header, acc ->
        acc
    end)
  end

  defp rate_kind("ratelimit-" <> name) do
    cond do
      name == "limit" or String.ends_with?(name, "-limit") -> :limit
      name == "remaining" or String.ends_with?(name, "-remaining") -> :remaining
      name == "reset" or String.ends_with?(name, "-reset") -> :reset
      true -> nil
    end
  end

  defp rate_kind(_name), do: nil
  defp stricter_limit(:reset, left, right), do: max(left, right)
  defp stricter_limit(_kind, left, right), do: min(left, right)
end
