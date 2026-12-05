defmodule TeslaMate.Api do
  use GenServer

  require Logger

  alias TeslaMate.Auth.Tokens
  alias TeslaMate.{Vehicles, Convert, FleetTelemetry}
  alias TeslaMate.FleetTelemetry.Session
  alias TeslaApi.{Auth, User}
  alias TeslaApi.Stream.Data, as: StreamData

  import Core.Dependency, only: [call: 3, call: 2]

  defmodule State do
    # 以下的時間都是單調時間（毫秒），`now` 可在測試中注入。
    #
    # `last_success_at` 是上次「成功」取得新權杖的時間，只用來算 30 秒的冷卻；
    # `backoff_until` 是刷新失敗後的退避期限，兩者分開記錄，失敗不會被寫成成功。
    defstruct name: nil,
              deps: %{},
              refresh_timer: nil,
              last_success_at: nil,
              backoff_until: nil,
              now: nil
  end

  @timeout :timer.minutes(2)
  # 兩次成功刷新之間的最短間隔。多台車同時收到 401 時，每台都會要求刷新，
  # 但刷新權杖是單次使用的旋轉權杖，只有第一個請求應該真的送往上游。
  @refresh_cooldown :timer.seconds(30)
  # 刷新失敗後的退避：期間內所有刷新要求（含排隊中的 401 通知）都不再送往上游，
  # 退避期滿後由計時器或下一個 401 重試。
  @retry_backoff :timer.minutes(5)
  # 同一個認證失敗週期的時間窗：窗內的 401 是同一輪請求的重複通知，不重複計入 fuse。
  @unauthorized_window :timer.seconds(30)
  @name __MODULE__

  # API

  def start_link(opts) do
    opts = Keyword.put_new(opts, :name, @name)
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  ## State

  def list_vehicles(name \\ @name), do: fetch_vehicle_list(name, false)

  @doc "啟動時僅預載已在線的車輛；重載清單不另查即時資料。"
  def list_vehicles_for_startup(name \\ @name), do: fetch_vehicle_list(name, true)

  defp fetch_vehicle_list(name, preload?) do
    with {:ok, auth} <- fetch_auth(name),
         {:ok, vehicles} <- TeslaApi.Vehicle.list(auth) |> handle_result(auth, name) do
      {:ok, if(preload?, do: preload_vehicles(vehicles, auth), else: vehicles)}
    end
  end

  def get_vehicle(name \\ @name, vin) do
    with {:ok, auth} <- fetch_auth(name) do
      TeslaApi.Vehicle.get(auth, vin)
      |> handle_result(auth, name)
    end
  end

  def get_vehicle_with_state(name \\ @name, vin)

  def get_vehicle_with_state(vin, opts) when is_list(opts),
    do: get_vehicle_with_state(@name, vin, opts)

  def get_vehicle_with_state(name, vin), do: get_vehicle_with_state(name, vin, [])

  def get_vehicle_with_state(name, vin, opts) do
    with {:ok, auth} <- fetch_auth(name) do
      TeslaApi.Vehicle.get_with_state(auth, vin, opts)
      |> handle_result(auth, name)
    end
  end

  @doc "為已登入的車輛接收 VIN 對應的遙測；不將權杖交給 MQTT 訂閱端。"
  def stream(name \\ @name, vin, receiver) do
    with {:ok, %Auth{}} <- fetch_auth(name) do
      if FleetTelemetry.enabled?() do
        Session.start_link(vin: vin, receiver: &deliver_telemetry(name, receiver, &1))
      else
        {:error, :telemetry_disabled}
      end
    end
  end

  defp deliver_telemetry(name, receiver, event) do
    case fetch_auth(name) do
      {:ok, %Auth{} = auth} -> receiver.(filter_telemetry_location(event, auth))
      {:error, :not_signed_in} -> :ok
    end
  end

  defp filter_telemetry_location(%StreamData{} = frame, %Auth{} = auth) do
    if Auth.has_scope?(auth, "vehicle_location") do
      frame
    else
      %StreamData{
        frame
        | est_lat: nil,
          est_lng: nil,
          elevation: nil,
          heading: nil,
          est_heading: nil
      }
      |> StreamData.drop_observed([:est_lat, :est_lng, :elevation, :heading, :est_heading])
    end
  end

  defp filter_telemetry_location(event, _auth), do: event

  ## Internals

  def signed_in?(name \\ @name) do
    case fetch_auth(name) do
      {:error, :not_signed_in} -> false
      {:ok, _} -> true
    end
  end

  @doc "回傳目前登入的 Fleet 區域與定位授權，不傳回權杖或原始 claims。"
  def fleet_authorization(name \\ @name) do
    with {:ok, %Auth{} = auth} <- fetch_auth(name) do
      {:ok, %{region: auth.region, location?: Auth.has_scope?(auth, "vehicle_location")}}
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

    # 呼叫端（各車的行程）判斷 401 是否為新的失敗週期時，用同一個時鐘。
    true = :ets.insert(name, clock: now)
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

    # 沒有 Client ID 就不可能刷新：最先檢查，連貼入的權杖都不必看，也不送出任何請求。
    # 接著檢查貼入的權杖內容，明顯貼錯時不會把刷新權杖送出去。
    with {:ok, _client_id} <- Auth.fetch_client_id(),
         {:ok, auth} <- Auth.validate_fleet_token(auth),
         {:ok, %Auth{} = refreshed} <- Auth.refresh(auth),
         # 實際要用的是刷新後的新權杖：同樣檢查必要的 scope 與 aud，並向上游確認區域。
         # 任何一關沒過，既有的權杖都原封不動；沒有核對完成之前，新權杖不寫入任何地方。
         {:ok, %Auth{} = refreshed} <- Auth.validate_fleet_token(refreshed),
         :ok <- User.verify_region(refreshed) do
      :ok = call(state.deps.auth, :save, [refreshed])
      true = insert_auth(state.name, refreshed)
      true = :ets.delete(state.name, :unauthorized_at)
      :ok = call(state.deps.vehicles, :restart)
      state = record_refresh(state, {:ok, refreshed})
      {:ok, state} = schedule_refresh(refreshed, state)
      :ok = :fuse.reset(fuse_name(state.name))

      {:reply, :ok, state}
    else
      {:error, %TeslaApi.Error{} = e} ->
        # 刷新是單次使用的旋轉權杖，但上次使用的刷新權杖最多仍有效 24 小時，
        # 所以失敗時保留已儲存的權杖，不替換也不刪除；稍後可直接再試。
        Logger.warning("Sign in refused: #{inspect(e.reason)}")
        {:reply, {:error, e}, state}
    end
  end

  def handle_call(:sign_out, _from, %State{name: name} = state) do
    :ets.delete(name, :auth)
    :ets.delete(name, :unauthorized_at)
    if is_reference(state.refresh_timer), do: Process.cancel_timer(state.refresh_timer)
    :ok = call(state.deps.auth, :delete_tokens)
    :ok = call(state.deps.vehicles, :restart)

    {:reply, :ok, %State{state | refresh_timer: nil, last_success_at: nil, backoff_until: nil}}
  end

  @impl true
  def handle_info(:refresh_auth, %State{name: name} = state) do
    case fetch_auth(name) do
      {:ok, tokens} ->
        case skip_refresh(state) do
          :backoff ->
            Logger.debug("Skipping token refresh: backing off after a failed refresh")
            {:noreply, state}

          :cooldown ->
            Logger.debug("Skipping token refresh: the last one was less than 30 seconds ago")
            {:noreply, state}

          nil ->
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
    result = Auth.refresh(tokens)
    state = record_refresh(state, result)

    case result do
      {:ok, refreshed_tokens} ->
        true = insert_auth(name, refreshed_tokens)
        :ok = call(state.deps.auth, :save, [refreshed_tokens])
        {:ok, state} = schedule_refresh(refreshed_tokens, state)
        :ok = :fuse.reset(fuse_name(name))
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Token refresh failed: #{inspect(reason, pretty: true)}")
        Logger.warning("Retrying in 5 minutes...")

        # 計時器在退避期限算出之後才建立，所以它觸發時退避一定已經結束。
        if is_reference(state.refresh_timer), do: Process.cancel_timer(state.refresh_timer)
        refresh_timer = Process.send_after(self(), :refresh_auth, @retry_backoff)

        {:noreply, %State{state | refresh_timer: refresh_timer}}
    end
  end

  # 成功與失敗分開記錄：成功才更新「上次成功」（冷卻用），失敗只開啟退避，
  # 而且退避從失敗發生的當下起算，不受刷新本身耗時影響。
  defp record_refresh(%State{now: now} = state, {:ok, %Auth{}}),
    do: %State{state | last_success_at: now.(), backoff_until: nil}

  defp record_refresh(%State{now: now} = state, {:error, _reason}),
    do: %State{state | backoff_until: now.() + @retry_backoff}

  # 退避優先於冷卻；兩者都不成立才真的送往上游。
  defp skip_refresh(%State{now: now} = state) do
    current = now.()

    cond do
      is_integer(state.backoff_until) and current < state.backoff_until ->
        :backoff

      is_integer(state.last_success_at) and current - state.last_success_at < @refresh_cooldown ->
        :cooldown

      true ->
        nil
    end
  end

  defp refresh_tokens(%Auth{} = tokens, %State{} = state) do
    case Application.get_env(:teslamate, :disable_token_refresh, false) do
      true ->
        Logger.info("Token refresh is disabled")
        {{:ok, tokens}, state}

      false ->
        result = Auth.refresh(tokens)

        if match?({:ok, %Auth{}}, result), do: Logger.info("Refreshed api tokens")

        {result, record_refresh(state, result)}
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
        handle_unauthorized(auth, name)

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
        {:ok, vehicles}

      {:ok, %TeslaApi.Vehicle{} = vehicle} ->
        {:ok, vehicle}
    end
  end

  # fuse 要數的是「不同的認證失敗週期」，不是同一輪請求的重複通知：
  #
  #   * 請求用的權杖已經不是目前的權杖：這則 401 屬於已經處理過的前一個週期，
  #     不計入、也不再通知刷新。
  #   * 同一個時間窗內只有第一則 401 計入並通知刷新，其餘是同一輪的重複通知。
  #     否則六台車同時收到 401，就會把 fuse 一次燒斷而登出。
  defp handle_unauthorized(%Auth{token: token}, name) do
    case fetch_auth(name) do
      {:ok, %Auth{token: ^token}} ->
        if new_failure_cycle?(name), do: melt(name), else: {:error, :unauthorized}

      {:ok, %Auth{}} ->
        {:error, :unauthorized}

      {:error, :not_signed_in} ->
        {:error, :not_signed_in}
    end
  end

  defp melt(name) do
    :ok = :fuse.melt(fuse_name(name))

    case :fuse.ask(fuse_name(name), :sync) do
      :blown ->
        true = :ets.delete(name, :auth)
        {:error, :not_signed_in}

      :ok ->
        send(name, :refresh_auth)
        {:error, :unauthorized}
    end
  end

  # 以 ETS 的比較並交換（compare-and-swap）決定誰是這個時間窗的第一則：
  # 多個行程同時進來時，只有一個能成功。
  defp new_failure_cycle?(name) do
    [clock: now] = :ets.lookup(name, :clock)
    current = now.()

    case :ets.lookup(name, :unauthorized_at) do
      [] ->
        :ets.insert_new(name, {:unauthorized_at, current})

      [{:unauthorized_at, last} = seen] ->
        current - last >= @unauthorized_window and
          :ets.select_replace(name, [{seen, [], [{:const, {:unauthorized_at, current}}]}]) == 1
    end
  end

  defp preload_vehicles(vehicles, auth) do
    preloaded =
      Task.async_stream(vehicles, &preload_vehicle(&1, auth),
        timeout: 40_000,
        on_timeout: :kill_task
      )

    Enum.zip_with(vehicles, preloaded, fn
      _original, {:ok, vehicle} -> vehicle
      original, {:exit, _reason} -> original
    end)
  end

  defp preload_vehicle(%TeslaApi.Vehicle{state: "online", vin: vin} = vehicle, auth) do
    case TeslaApi.Vehicle.get_with_state(auth, vin, include_location: not vehicle.hide_private) do
      {:ok, %TeslaApi.Vehicle{} = details} ->
        %TeslaApi.Vehicle{
          details
          | id: vehicle.id,
            vehicle_id: vehicle.vehicle_id,
            vin: vin,
            state: vehicle.state,
            display_name: details.display_name || vehicle.display_name,
            hide_private: vehicle.hide_private or details.hide_private
        }

      {:error, _reason} ->
        vehicle
    end
  end

  defp preload_vehicle(%TeslaApi.Vehicle{} = vehicle, _auth), do: vehicle

  defp fuse_name(name), do: :"#{name}.unauthorized"
end
