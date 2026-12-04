defmodule TeslaMate.Api do
  use GenServer

  require Logger

  alias TeslaMate.Auth.Tokens
  alias TeslaMate.{Vehicles, Convert}
  alias TeslaApi.{Auth, User}

  import Core.Dependency, only: [call: 3, call: 2]

  defmodule State do
    # `last_refresh_at` 與 `now` 用於刷新冷卻：以單調時間（毫秒）計，
    # `now` 可在測試中注入。
    defstruct name: nil, deps: %{}, refresh_timer: nil, last_refresh_at: nil, now: nil
  end

  @timeout :timer.minutes(2)
  # 兩次實際刷新之間的最短間隔。多台車同時收到 401 時，每台都會要求刷新，
  # 但刷新權杖是單次使用的旋轉權杖，只有第一個請求應該真的送往上游。
  @refresh_cooldown :timer.seconds(30)
  @name __MODULE__

  # API

  def start_link(opts) do
    opts = Keyword.put_new(opts, :name, @name)
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  ## State

  def list_vehicles(name \\ @name) do
    with {:ok, auth} <- fetch_auth(name) do
      TeslaApi.Vehicle.list(auth)
      |> handle_result(auth, name)
    end
  end

  def get_vehicle(name \\ @name, id) do
    with {:ok, auth} <- fetch_auth(name) do
      TeslaApi.Vehicle.get(auth, id)
      |> handle_result(auth, name)
    end
  end

  def get_vehicle_with_state(name \\ @name, id) do
    with {:ok, auth} <- fetch_auth(name) do
      TeslaApi.Vehicle.get_with_state(auth, id)
      |> handle_result(auth, name)
    end
  end

  def stream(name \\ @name, vid, receiver) do
    with {:ok, %Auth{} = auth} <- fetch_auth(name) do
      TeslaApi.Stream.start_link(auth: auth, vehicle_id: vid, receiver: receiver)
    end
  end

  ## Internals

  def signed_in?(name \\ @name) do
    case fetch_auth(name) do
      {:error, :not_signed_in} -> false
      {:ok, _} -> true
    end
  end

  def sign_in(name \\ @name, %Tokens{} = tokens) do
    case fetch_auth(name) do
      {:error, :not_signed_in} -> GenServer.call(name, {:sign_in, tokens}, @timeout)
      {:ok, %Auth{}} -> {:error, :already_signed_in}
    end
  end

  def sign_out(name \\ @name) do
    case fetch_auth(name) do
      {:error, :not_signed_in} -> {:error, :not_signed_in}
      {:ok, %Auth{}} -> GenServer.call(name, :sign_out, @timeout)
    end
  end

  # Callbacks

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    deps = %{
      auth: Keyword.get(opts, :auth, TeslaMate.Auth),
      vehicles: Keyword.get(opts, :vehicles, Vehicles)
    }

    :ok =
      :fuse.install(
        fuse_name(name),
        {{:standard, 5, :timer.minutes(10)}, {:reset, :timer.hours(9999)}}
      )

    ^name = :ets.new(name, [:named_table, :set, :public, read_concurrency: true])
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    state = %State{name: name, deps: deps, now: now}

    state =
      case call(deps.auth, :get_tokens) do
        %Tokens{access: at, refresh: rt} when is_binary(at) and is_binary(rt) ->
          # 儲存的權杖不重新驗證：是否有效交由刷新端點判定。
          restored_tokens =
            Auth.with_claims(%Auth{token: at, refresh_token: rt, expires_in: 10 * 60})

          {result, state} = refresh_tokens(restored_tokens, state)

          {:ok, state} =
            case result do
              {:ok, refreshed_tokens} ->
                :ok = call(deps.auth, :save, [refreshed_tokens])
                true = insert_auth(name, refreshed_tokens)
                schedule_refresh(refreshed_tokens, state)

              {:error, reason} ->
                Logger.warning("Token refresh failed: #{inspect(reason, pretty: true)}")
                true = insert_auth(name, restored_tokens)
                schedule_refresh(restored_tokens, state)
            end

          state

        %Tokens{access: :error, refresh: :error} ->
          Logger.warning("Could not decrypt API tokens!")
          state

        _ ->
          state
      end

    {:ok, state}
  end

  @impl true
  def handle_call({:sign_in, %Tokens{} = tokens}, _from, %State{} = state) do
    auth = %Auth{token: tokens.access, refresh_token: tokens.refresh}

    # 先檢查貼入的權杖內容，明顯貼錯時不會把刷新權杖送出去。
    with {:ok, auth} <- Auth.validate_fleet_token(auth),
         {{:ok, %Auth{} = auth}, state} <- refresh_upstream(auth, state) do
      # 刷新權杖是單次使用的旋轉權杖：舊的已被用掉，所以先保存新的，再確認區域。
      :ok = call(state.deps.auth, :save, [auth])

      case User.verify_region(auth) do
        :ok ->
          true = insert_auth(state.name, auth)
          :ok = call(state.deps.vehicles, :restart)
          {:ok, state} = schedule_refresh(auth, state)
          :ok = :fuse.reset(fuse_name(state.name))

          {:reply, :ok, state}

        {:error, %TeslaApi.Error{} = e} ->
          # 區域不符或無法確認：不登入，也不留下這組權杖。
          :ok = call(state.deps.auth, :delete_tokens)
          {:reply, {:error, e}, state}
      end
    else
      {:error, %TeslaApi.Error{} = e} -> {:reply, {:error, e}, state}
      {{:error, %TeslaApi.Error{} = e}, state} -> {:reply, {:error, e}, state}
    end
  end

  def handle_call(:sign_out, _from, %State{name: name} = state) do
    :ets.delete(name, :auth)
    if is_reference(state.refresh_timer), do: Process.cancel_timer(state.refresh_timer)
    :ok = call(state.deps.auth, :delete_tokens)
    :ok = call(state.deps.vehicles, :restart)
    {:reply, :ok, %State{state | refresh_timer: nil, last_refresh_at: nil}}
  end

  @impl true
  def handle_info(:refresh_auth, %State{name: name} = state) do
    case fetch_auth(name) do
      {:ok, tokens} ->
        if cooling_down?(state) do
          Logger.debug("Skipping token refresh: the last one was less than 30 seconds ago")
          {:noreply, state}
        else
          Logger.info("Refreshing access token ...")
          refresh(tokens, state)
        end

      {:error, reason} ->
        Logger.warning("Cannot refresh access token: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Logger.info("#{__MODULE__} / unhandled message: #{inspect(msg, pretty: true)}")
    {:noreply, state}
  end

  ## Private

  defp refresh(%Auth{} = tokens, %State{name: name} = state) do
    case refresh_upstream(tokens, state) do
      {{:ok, refreshed_tokens}, state} ->
        true = insert_auth(name, refreshed_tokens)
        :ok = call(state.deps.auth, :save, [refreshed_tokens])
        {:ok, state} = schedule_refresh(refreshed_tokens, state)
        :ok = :fuse.reset(fuse_name(name))
        {:noreply, state}

      {{:error, reason}, state} ->
        Logger.warning("Token refresh failed: #{inspect(reason, pretty: true)}")
        Logger.warning("Retrying in 5 minutes...")

        if is_reference(state.refresh_timer), do: Process.cancel_timer(state.refresh_timer)
        refresh_timer = Process.send_after(self(), :refresh_auth, :timer.minutes(5))

        {:noreply, %State{state | refresh_timer: refresh_timer}}
    end
  end

  # 每一次真正送往上游的刷新都計入冷卻，不論成功與否：失敗時重打只會多燒一次
  # 單次使用的刷新權杖，改由 5 分鐘後的計時器重試。
  defp refresh_upstream(%Auth{} = tokens, %State{} = state) do
    result = Auth.refresh(tokens)
    {result, %State{state | last_refresh_at: state.now.()}}
  end

  defp cooling_down?(%State{last_refresh_at: nil}), do: false

  defp cooling_down?(%State{last_refresh_at: last, now: now}),
    do: now.() - last < @refresh_cooldown

  defp refresh_tokens(%Auth{} = tokens, %State{} = state) do
    case Application.get_env(:teslamate, :disable_token_refresh, false) do
      true ->
        Logger.info("Token refresh is disabled")
        {{:ok, tokens}, state}

      false ->
        case refresh_upstream(tokens, state) do
          {{:ok, %Auth{}}, _state} = refreshed ->
            Logger.info("Refreshed api tokens")
            refreshed

          {{:error, _reason}, _state} = failed ->
            failed
        end
    end
  end

  defp schedule_refresh(%Auth{} = auth, %State{} = state) do
    ms =
      auth.expires_in
      |> Kernel.*(0.75)
      |> round()
      |> :timer.seconds()

    duration =
      ms
      |> div(1000)
      |> Convert.sec_to_str()
      |> Enum.reject(&String.ends_with?(&1, "s"))
      |> Enum.join(" ")

    Logger.info("Scheduling token refresh in #{duration}")

    if is_reference(state.refresh_timer), do: Process.cancel_timer(state.refresh_timer)
    refresh_timer = Process.send_after(self(), :refresh_auth, ms)

    {:ok, %State{state | refresh_timer: refresh_timer}}
  end

  defp insert_auth(name, %Auth{} = auth) do
    :ets.insert(name, auth: auth)
  end

  defp fetch_auth(name) do
    case :ets.lookup(name, :auth) do
      [auth: %Auth{} = auth] -> {:ok, auth}
      [] -> {:error, :not_signed_in}
    end
  rescue
    _ in ArgumentError -> {:error, :not_signed_in}
  end

  defp handle_result(result, auth, name) do
    case result do
      {:error, %TeslaApi.Error{reason: :unauthorized}} ->
        :ok = :fuse.melt(fuse_name(name))

        case :fuse.ask(fuse_name(name), :sync) do
          :blown ->
            true = :ets.delete(name, :auth)
            {:error, :not_signed_in}

          :ok ->
            send(name, :refresh_auth)
            {:error, :unauthorized}
        end

      # 限流要先於其他帶有回應的錯誤比對，否則 retry-after 秒數會遺失。
      {:error, %TeslaApi.Error{reason: :too_many_requests, message: retry_after}} ->
        Logger.warning("TeslaApi.Error / :too_many_requests #{retry_after}")
        {:error, :too_many_requests, retry_after}

      # 只記錄狀態碼與原因，不記錄上游回應本文。
      {:error, %TeslaApi.Error{reason: reason, env: %Tesla.Env{status: status}}} ->
        Logger.error("TeslaApi.Error / #{status} – #{inspect(reason)}")
        {:error, reason}

      {:error, %TeslaApi.Error{reason: reason, message: msg}} ->
        if is_binary(msg) and msg != "", do: Logger.warning("TeslaApi.Error / #{msg}")
        {:error, reason}

      {:ok, vehicles} when is_list(vehicles) ->
        vehicles =
          vehicles
          |> Task.async_stream(&preload_vehicle(&1, auth), timeout: 32_500)
          |> Enum.map(fn {:ok, vehicle} -> vehicle end)

        {:ok, vehicles}

      {:ok, %TeslaApi.Vehicle{} = vehicle} ->
        {:ok, vehicle}
    end
  end

  defp preload_vehicle(%TeslaApi.Vehicle{state: "online", id: id} = vehicle, auth) do
    case TeslaApi.Vehicle.get_with_state(auth, id) do
      {:ok, %TeslaApi.Vehicle{} = vehicle} ->
        vehicle

      {:error, reason} ->
        Logger.warning("TeslaApi.Error / #{inspect(reason, pretty: true)}")
        vehicle
    end
  end

  defp preload_vehicle(%TeslaApi.Vehicle{} = vehicle, _state), do: vehicle

  defp fuse_name(name), do: :"#{name}.unauthorized"
end
