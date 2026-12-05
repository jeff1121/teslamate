defmodule TeslaMate.FleetTelemetry do
  @moduledoc "訂閱車輛遙測的獨立監督樹，不依賴對外 MQTT 發布。"

  use Supervisor

  alias TeslaApi.Config
  alias TeslaMate.FleetTelemetry.{Connection, MqttHandler, Session}

  def enabled?, do: Config.telemetry().enabled

  @doc "訂閱端已連上 broker；不代表任一車輛已送出訊號。"
  def connected?, do: enabled?() and MqttHandler.connected?()

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    telemetry = Config.telemetry()

    children =
      if telemetry.enabled do
        transport = Keyword.get(opts, :connection, Tortoise311.Connection)
        [Session.registry_spec(), {Connection, transport}]
      else
        []
      end

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
