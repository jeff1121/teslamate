defmodule TeslaMateWeb.SignInLive.Index do
  use TeslaMateWeb, :live_view

  import Core.Dependency, only: [call: 3]
  alias TeslaApi.Config
  alias TeslaMate.{Auth, Api}

  require Logger

  on_mount {TeslaMateWeb.InitAssigns, :locale}

  @impl true
  def mount(_params, _session, socket) do
    assigns = %{
      api: get_api(socket),
      page_title: gettext("Sign in"),
      error: nil,
      signing_in: false,
      fleet_region: Config.region(),
      client_id_configured?: match?({:ok, _}, TeslaApi.Auth.fetch_client_id()),
      changeset: Auth.change_tokens()
    }

    {:ok, assign(socket, assigns)}
  end

  @impl true
  def handle_event("validate", %{"tokens" => attrs}, socket) when is_map(attrs) do
    changeset = attrs |> Auth.change_tokens() |> Map.put(:action, :update) |> without_values()
    {:noreply, assign(socket, changeset: changeset, error: nil)}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  # 同時只允許一次登入，避免重複使用已輪替的更新權杖。
  def handle_event("sign_in", _, %{assigns: %{signing_in: true}} = socket), do: {:noreply, socket}

  def handle_event("sign_in", _, %{assigns: %{client_id_configured?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("sign_in", %{"tokens" => attrs}, socket) when is_map(attrs) do
    case attrs |> Auth.change_tokens() |> Ecto.Changeset.apply_action(:insert) do
      {:ok, tokens} ->
        api = socket.assigns.api

        {:noreply,
         socket
         |> assign(signing_in: true, error: nil)
         |> start_async(:sign_in, fn -> call(api, :sign_in, [tokens]) end)}

      {:error, changeset} ->
        {:noreply, assign(socket, changeset: without_values(changeset), error: nil)}
    end
  end

  def handle_event("sign_in", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:sign_in, {:ok, :ok}, socket) do
    Process.sleep(250)
    {:noreply, redirect_to_carlive(socket)}
  end

  def handle_async(:sign_in, {:ok, {:error, :already_signed_in}}, socket) do
    {:noreply, redirect(socket, to: Routes.car_path(socket, :index))}
  end

  def handle_async(:sign_in, {:ok, {:error, %TeslaApi.Error{reason: reason}}}, socket) do
    {:noreply, assign(socket, error: sign_in_error(reason), signing_in: false)}
  end

  def handle_async(:sign_in, {:ok, {:error, _reason}}, socket) do
    {:noreply, assign(socket, error: sign_in_error(:unknown), signing_in: false)}
  end

  def handle_async(:sign_in, {:exit, _reason}, socket) do
    # 即使例外不是經過遮蔽的權杖結構，也不寫入原始原因或堆疊。
    Logger.error("Fleet 登入工作異常結束")
    message = gettext("Sign in failed, see the logs for details")
    {:noreply, assign(socket, error: message, signing_in: false)}
  end

  defp sign_in_error(:missing_client_id),
    do: gettext("Set TESLA_FLEET_CLIENT_ID and restart TeslaMate before signing in.")

  defp sign_in_error(:invalid_tokens),
    do: gettext("Tokens are invalid. Get a new pair from the same Fleet application.")

  defp sign_in_error(:incorrect_region),
    do:
      gettext(
        "These tokens are for a different Fleet region. Check TESLA_FLEET_REGION and authorize again."
      )

  defp sign_in_error(:missing_required_scope),
    do:
      gettext(
        "These tokens lack vehicle_device_data. Authorize that permission and get new tokens."
      )

  defp sign_in_error(:partner_not_registered),
    do: gettext("Complete Partner registration in this Fleet region before signing in.")

  defp sign_in_error(_reason),
    do: gettext("Token refresh failed. Check your Fleet application settings and try again.")

  # 保留驗證狀態與錯誤，但不把權杖放進用來重繪的 socket assigns。
  defp without_values(changeset), do: %{changeset | changes: %{}, params: nil}

  defp get_api(socket) do
    case get_connect_params(socket) do
      %{api: api} -> api
      _ -> Api
    end
  end

  defp redirect_to_carlive(socket) do
    socket
    |> put_flash(:success, gettext("Signed in successfully"))
    |> redirect(to: Routes.car_path(socket, :index))
  end
end
