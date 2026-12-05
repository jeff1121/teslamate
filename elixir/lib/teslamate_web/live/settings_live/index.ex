defmodule TeslaMateWeb.SettingsLive.Index do
  use TeslaMateWeb, :live_view

  require Logger

  alias TeslaApi.Usage
  alias TeslaMate.Settings.{GlobalSettings, CarSettings}
  alias TeslaMate.{Log, Settings, Updater, Api, Vehicles, FleetTelemetry, Import}
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMateWeb.{CarTitle, VehicleReload}

  on_mount {TeslaMateWeb.InitAssigns, :locale}

  @impl true
  def mount(_params, %{"settings" => settings}, socket) do
    assigns = %{
      addresses_migrated?: addresses_migrated?(),
      car_settings: Settings.get_car_settings() |> prepare(),
      car: nil,
      global_settings: settings |> prepare(),
      update: Updater.get_update(),
      refreshing_addresses?: nil,
      refresh_error: nil,
      reloading_vehicles?: false,
      vehicle_reload: nil,
      page_title: gettext("Settings")
    }

    if connected?(socket), do: schedule_fleet_status()
    {:ok, socket |> assign(assigns) |> assign_fleet_status()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    %{car_settings: settings, car: car} = socket.assigns

    car =
      with id when not is_nil(id) <- Map.get(params, "car"),
           {id, ""} <- Integer.parse(id),
           true <- List.keymember?(settings, id, 0) do
        id
      else
        _ -> car || first_car_id(settings)
      end

    {:noreply, socket |> assign(car: car) |> assign_fleet_status()}
  end

  @impl true
  def handle_event("car", %{"id" => id}, socket) do
    {:noreply, add_params(socket, car: id)}
  end

  def handle_event("move_car", %{"direction" => direction, "id" => id}, socket)
      when direction in ["up", "down"] do
    with {id, ""} <- Integer.parse(id),
         {:ok, _car_order} <- Log.move_car(id, String.to_existing_atom(direction)) do
      {:noreply, assign(socket, :car_settings, Settings.get_car_settings() |> prepare())}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("move_car", _params, socket), do: {:noreply, socket}

  def handle_event("change", %{"global_settings" => %{"ui" => ui}}, %{assigns: %{locale: lo}} = s)
      when ui != lo do
    {:noreply, redirect(s, to: Routes.live_path(s, __MODULE__, locale: ui))}
  end

  def handle_event("change", %{"global_settings" => params}, %{assigns: assigns} = socket) do
    %GlobalSettings{language: language} = settings = assigns.global_settings.original

    socket =
      if params["language"] in [nil, language] do
        assign_global_settings(socket, Settings.update_global_settings(settings, params))
      else
        # Changing the language fetches all addresses from OpenStreetMap,
        # which takes a while. An error of the previous attempt is obsolete.
        socket
        |> assign(refreshing_addresses?: true, refresh_error: nil)
        |> start_async(:update_global_settings, fn ->
          Settings.update_global_settings(settings, params)
        end)
      end

    {:noreply, socket}
  end

  def handle_event("change", params, %{assigns: %{car_settings: settings, car: id}} = socket) do
    with car_params when is_map(car_params) <- params["car_settings_#{id}"],
         {^id, entry} <- List.keyfind(settings, id, 0) do
      # 即使收到停用欄位的隱藏值或人工送出的事件，也保留單車設定。
      params =
        if telemetry_enabled?(), do: car_params, else: Map.delete(car_params, "use_streaming_api")

      settings =
        entry.original
        |> Settings.update_car_settings(params)
        |> case do
          {:error, changeset} ->
            Logger.warning(inspect(changeset))
            List.keyreplace(settings, id, 0, {id, %{entry | changeset: changeset}})

          {:ok, car_settings} ->
            new_entry = %{
              original: car_settings,
              changeset: Settings.change_car_settings(car_settings)
            }

            List.keyreplace(settings, id, 0, {id, new_entry})
        end

      {:noreply, assign(socket, :car_settings, settings) |> assign_fleet_status()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("sign_out", _params, socket) do
    :ok = Api.sign_out()
    {:noreply, redirect(socket, to: Routes.car_path(socket, :index))}
  end

  # One (billed) call to the Tesla API per click, see Vehicles.discover/0.
  def handle_event("reload_vehicles", _params, %{assigns: %{reloading_vehicles?: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("reload_vehicles", _params, socket) do
    socket =
      socket
      |> assign(reloading_vehicles?: true, vehicle_reload: nil)
      |> start_async(:reload_vehicles, fn -> Vehicles.discover() end)

    {:noreply, socket}
  end

  @impl true
  def handle_async(:reload_vehicles, {:ok, {:error, :not_signed_in}}, socket) do
    {:noreply, redirect(socket, to: Routes.live_path(socket, TeslaMateWeb.SignInLive.Index))}
  end

  def handle_async(:reload_vehicles, {:ok, result}, socket) do
    socket =
      socket
      |> assign(reloading_vehicles?: false, vehicle_reload: VehicleReload.hint(result))
      |> assign(car_settings: Settings.get_car_settings() |> prepare())

    {:noreply, socket}
  end

  def handle_async(:reload_vehicles, {:exit, reason}, socket) do
    Logger.warning("Reloading vehicles failed: #{inspect(reason)}")

    {:noreply,
     assign(socket, reloading_vehicles?: false, vehicle_reload: VehicleReload.crashed())}
  end

  def handle_async(:update_global_settings, {:ok, result}, socket) do
    socket =
      socket
      |> assign(refreshing_addresses?: false)
      |> assign_global_settings(result)

    {:noreply, socket}
  end

  def handle_async(:update_global_settings, {:exit, reason}, socket) do
    Logger.error("Updating settings failed: #{inspect(reason, pretty: true)}")

    {:noreply,
     assign(socket, refreshing_addresses?: false, refresh_error: gettext("An error occurred"))}
  end

  @impl true
  def handle_info(:refresh_fleet_status, socket) do
    schedule_fleet_status()
    {:noreply, assign_fleet_status(socket)}
  end

  def handle_info(msg, socket) do
    Logger.debug("Unexpected message: #{inspect(msg, pretty: true)}")
    {:noreply, socket}
  end

  # Private

  defp assign_fleet_status(socket) do
    enabled? = telemetry_enabled?()

    authorization =
      case Api.fleet_authorization() do
        {:ok, authorization} -> authorization
        {:error, :not_signed_in} -> nil
      end

    assign(socket,
      telemetry_enabled?: enabled?,
      telemetry_connected?: enabled? and FleetTelemetry.connected?(),
      fleet_authorization: authorization,
      fleet_vehicle_location_denied?: vehicle_location_denied?(socket.assigns.car, authorization),
      fleet_usage: fleet_usage()
    )
  end

  defp vehicle_location_denied?(car, %{location?: true}) when is_integer(car),
    do: Vehicle.location_denied?(car)

  defp vehicle_location_denied?(_car, _authorization), do: false

  # 讀取記憶體內的狀態、授權與用量，不為畫面向 Tesla 發送請求。
  defp schedule_fleet_status,
    do: Process.send_after(self(), :refresh_fleet_status, :timer.seconds(5))

  defp telemetry_enabled?, do: FleetTelemetry.enabled?() and not Import.enabled?()

  defp fleet_usage do
    %{counts: counts, rate_limits: limits} = Usage.snapshot()

    counts
    |> Enum.group_by(fn {{endpoint, _status}, _count} -> endpoint end)
    |> Enum.map(fn {endpoint, records} ->
      status_counts = Map.new(records, fn {{_, status}, count} -> {status, count} end)
      rate_limits = Map.get(limits, endpoint, %{})

      %{
        endpoint: endpoint,
        total: status_counts |> Map.values() |> Enum.sum(),
        payment_required: Map.get(status_counts, :payment_required, 0),
        too_many_requests: Map.get(status_counts, :too_many_requests, 0),
        limit: rate_limits[:limit],
        remaining: rate_limits[:remaining],
        reset: rate_limits[:reset]
      }
    end)
    |> Enum.sort_by(& &1.endpoint)
  end

  @language_tags (GlobalSettings.supported_languages() ++
                    [
                      {"Norwegian", "nb"},
                      {"Chinese (simplified)", "zh_Hans"},
                      {"Chinese (traditional)", "zh_Hant"}
                    ])
                 |> Enum.map(fn {key, val} -> {val, key} end)
                 |> Enum.into(%{})

  @supported_ui_languages TeslaMateWeb.Gettext
                          |> Gettext.known_locales()
                          |> Enum.map(&{Map.get(@language_tags, &1, &1), &1})
                          |> Enum.sort_by(&elem(&1, 0))

  defp supported_ui_languages, do: @supported_ui_languages

  defp addresses_migrated? do
    alias TeslaMate.Log.{Drive, ChargingProcess}
    alias TeslaMate.Repo

    import Ecto.Query

    count_drives =
      from(d in Drive,
        select: count(),
        where:
          (is_nil(d.start_address_id) or is_nil(d.end_address_id)) and
            (not is_nil(d.start_position_id) and not is_nil(d.end_position_id))
      )

    count_charges =
      from(c in ChargingProcess,
        select: count(),
        where: is_nil(c.address_id) and not is_nil(c.position_id)
      )

    [d, c] =
      count_drives
      |> union_all(^count_charges)
      |> Repo.all()

    d + c == 0
  end

  defp assign_global_settings(socket, result) do
    case result do
      {:ok, settings} ->
        assign(socket, global_settings: prepare(settings))

      {:error, %Ecto.Changeset{data: %GlobalSettings{}} = changeset} ->
        assign(socket,
          global_settings: Map.put(socket.assigns.global_settings, :changeset, changeset)
        )

      {:error, reason} ->
        Logger.warning("Updating settings failed: #{inspect(reason, pretty: true)}")

        assign(socket,
          refresh_error:
            gettext(
              "There was a problem retrieving data from OpenStreetMap. Please try again later."
            )
        )
    end
  end

  defp add_params(socket, params) do
    push_navigate(socket, to: Routes.live_path(socket, __MODULE__, params), replace: true)
  end

  defp first_car_id([{id, _} | _]), do: id
  defp first_car_id([]), do: nil

  defp prepare(%GlobalSettings{} = settings) do
    %{original: settings, changeset: Settings.change_global_settings(settings)}
  end

  defp prepare(settings) do
    Enum.map(settings, fn %CarSettings{car: car} = s ->
      {car.id, %{original: s, changeset: Settings.change_car_settings(s)}}
    end)
  end
end
