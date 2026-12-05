# Tortoise311 的 GenServer 異常結束時，Logger 可能檢視含認證資料的 CONNECT 狀態。
require Protocol
Protocol.derive(Inspect, Tortoise311.Package.Connect, except: [:user_name, :password])

defmodule TeslaMate.FleetTelemetry.Connection do
  @moduledoc false
  use GenServer

  require Logger

  alias TeslaApi.Config
  alias TeslaApi.Config.Telemetry
  alias TeslaMate.FleetTelemetry.MqttHandler
  alias Tortoise311.Transport

  # 一般斷線由 Tortoise311 重連；TLS 或程序錯誤則在此退避，不能拖垮 REST。
  @restart_delay :timer.seconds(30)

  def start_link(client), do: GenServer.start_link(__MODULE__, client)

  @impl true
  def init(client) do
    Process.flag(:trap_exit, true)
    client_id = "tm-fleet-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    {:ok, {client, client_id, nil}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, {client, client_id, nil} = state) do
    case start_connection(client, client_id) do
      {:ok, pid} -> {:noreply, {client, client_id, pid}}
      :error -> retry(state)
    end
  end

  @impl true
  def handle_info(:connect, {_, _, nil} = state), do: handle_continue(:connect, state)

  def handle_info({:EXIT, pid, _reason}, {client, client_id, pid}) do
    retry({client, client_id, nil})
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, {_, _, pid}) when is_pid(pid) do
    Process.exit(pid, :shutdown)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp retry(state) do
    Logger.warning("Fleet Telemetry 訂閱端已停止，30 秒後重試；請確認 broker 與 TLS 設定。")
    Process.send_after(self(), :connect, @restart_delay)
    {:noreply, state}
  end

  # 監督樹的 child spec 不攜帶認證資料，也不轉送上游的啟動錯誤。
  defp start_connection(client, client_id) do
    config = Config.telemetry()
    base = config.topic_base

    case client.start_link(
           client_id: client_id,
           user_name: config.username,
           password: config.password,
           server: server(config),
           handler: {MqttHandler, [topic_base: base, track_connection: true]},
           subscriptions: [
             {base <> "/+/v/+", 1},
             {base <> "/+/connectivity", 1},
             {base <> "/+/errors/+", 1}
           ]
         ) do
      {:ok, pid} -> {:ok, pid}
      _error -> :error
    end
  rescue
    _error -> :error
  catch
    :exit, _reason -> :error
  end

  defp server(%Telemetry{tls: true, host: host, port: port}) do
    {Transport.SSL, host: host, port: port, verify: :verify_peer, cacertfile: CAStore.file_path()}
  end

  defp server(%Telemetry{tls: false, host: host, port: port}),
    do: {Transport.Tcp, host: host, port: port}
end
