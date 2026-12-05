defmodule TelemetryMock do
  @moduledoc """
  注入 `:deps_telemetry` 以模擬全域 Fleet Telemetry 狀態，不改應用程式環境。

  預設啟用遙測但 broker 未連線；車輛可以開啟 Session，但不會延長 REST 輪詢。
  測試可用 `put/3` 模擬 broker 連線。
  """

  use Agent

  def start_link(opts) do
    state = %{
      enabled: Keyword.get(opts, :enabled, true),
      connected: Keyword.get(opts, :connected, false)
    }

    Agent.start_link(fn -> state end, name: Keyword.fetch!(opts, :name))
  end

  def put(name, key, value) when key in [:enabled, :connected],
    do: Agent.update(name, &Map.put(&1, key, value))

  # Vehicles 啟動的測試車輛預設啟用遙測，但不連 broker。
  def enabled?(:default), do: true
  def enabled?(name), do: Agent.get(name, & &1.enabled)

  def connected?(:default), do: false
  def connected?(name), do: Agent.get(name, &(&1.enabled and &1.connected))
end
