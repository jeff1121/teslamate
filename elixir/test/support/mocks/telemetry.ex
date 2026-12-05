defmodule TelemetryMock do
  @moduledoc """
  The vehicle's view of the global Fleet Telemetry state, as an injected
  dependency (`:deps_telemetry`), so a test never changes the application
  environment.

  By default telemetry is enabled but the broker is not connected: the
  vehicle opens a telemetry session, while the longer REST intervals stay off
  until a test connects the broker with `put/2`.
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

  # The stateless default of a vehicle that a test starts through the
  # supervision of `Vehicles` (see VehicleMock): enabled, broker not connected.
  def enabled?(:default), do: true
  def enabled?(name), do: Agent.get(name, & &1.enabled)

  def connected?(:default), do: false
  def connected?(name), do: Agent.get(name, &(&1.enabled and &1.connected))
end
