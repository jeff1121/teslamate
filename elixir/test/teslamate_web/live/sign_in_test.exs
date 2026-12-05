defmodule TeslaMateWeb.SignInLiveTest do
  use TeslaMateWeb.ConnCase

  import Mock
  import TestHelper, only: [eventually: 1]

  alias TeslaApi.Config
  alias TeslaMate.Api

  defp start_api(name, sign_in) do
    api_name = :"api_#{name}"

    {:ok, _pid} = start_supervised({ApiMock, name: api_name, pid: self(), sign_in: sign_in})

    api_name
  end

  # 從標籤選擇合成組態與登入回應，不向 Tesla 發送請求。
  setup %{test: name, conn: conn} = context do
    previous = Application.fetch_env!(:teslamate, Config)
    client_id = Map.get(context, :client_id, "synthetic-client-id")
    region = Map.get(context, :fleet_region, "na")

    config =
      Config.load!(
        &Map.get(%{"TESLA_FLEET_CLIENT_ID" => client_id, "TESLA_FLEET_REGION" => region}, &1)
      )

    Application.put_env(:teslamate, Config, config)
    on_exit(fn -> Application.put_env(:teslamate, Config, previous) end)

    api = start_api(name, Map.get(context, :sign_in, :ok))
    conn = put_connect_params(conn, %{api: {ApiMock, api}})
    [conn: conn, api: api]
  end

  @tag client_id: nil, fleet_region: "eu"
  test "缺少 Client ID 時顯示區域並阻擋直接送出的事件", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, "/sign_in")
    assert has_element?(view, "#fleet-region", "eu")
    assert has_element?(view, "#fleet-client-status", "TESLA_FLEET_CLIENT_ID")

    params = %{tokens: %{access: "$access", refresh: "$refresh"}}
    assert has_element?(view, "#tokens button[disabled]")
    render_submit(view, :sign_in, params)
    refute_receive {ApiMock, {:sign_in, _tokens}}, 50
  end

  test "貼入第二組權杖時不觸發重繪，無效提交亦不回顯內容", %{conn: conn} do
    assert {:ok, view, html} = live(conn, "/sign_in")
    refute has_element?(view, "#tokens[phx-change]")
    assert has_element?(view, "#tokens input[type=password][name='tokens[access]']")
    assert has_element?(view, "#tokens input[type=password][name='tokens[refresh]']")
    refute html =~ "synthetic-client-id"
    refute html =~ "docs.teslamate.org/docs/installation/tokens"

    html = render_submit(view, :sign_in, %{tokens: %{access: "$access"}})
    refute html =~ "$access"
    refute_receive {ApiMock, {:sign_in, _tokens}}, 50
  end

  defp token_form(view),
    do: form(view, "#tokens", tokens: %{access: "$access", refresh: "$refresh"})

  defp submit_tokens(conn) do
    assert {:ok, view, _html} = live(conn, "/sign_in")

    view |> token_form() |> render_submit()

    assert_receive {ApiMock,
                    {:sign_in, %TeslaMate.Auth.Tokens{access: "$access", refresh: "$refresh"}}}

    view
  end

  test "signs in with api tokens", %{conn: conn} do
    view = submit_tokens(conn)

    assert_redirect(view, "/", 1000)
  end

  @tag sign_in: {:error, %TeslaApi.Error{reason: :invalid_tokens, message: "login_required"}}
  test "says the tokens are invalid if the auth server rejects them", %{conn: conn} do
    view = submit_tokens(conn)

    eventually(fn -> assert render(view) =~ "Tokens are invalid" end)
  end

  @tag sign_in:
         {:error,
          %TeslaApi.Error{reason: :token_refresh, message: "synthetic-upstream-sensitive-body"}}
  test "權杖刷新失敗不顯示上游的原始錯誤", %{conn: conn} do
    view = submit_tokens(conn)

    eventually(fn ->
      assert has_element?(view, "#fleet-sign-in-error", "Token refresh failed.")
      refute render(view) =~ "synthetic-upstream-sensitive-body"
    end)
  end

  for {reason, message} <- [
        {:missing_client_id, "Set TESLA_FLEET_CLIENT_ID"},
        {:incorrect_region, "different Fleet region"},
        {:missing_required_scope, "vehicle_device_data"},
        {:partner_not_registered, "Complete Partner registration"}
      ] do
    @tag sign_in: {:error, %TeslaApi.Error{reason: reason, message: "synthetic-upstream-error"}}
    test "以固定指引呈現 #{reason}", %{conn: conn} do
      view = submit_tokens(conn)
      eventually(fn -> assert has_element?(view, "#fleet-sign-in-error", unquote(message)) end)
      refute render(view) =~ "synthetic-upstream-error"
    end
  end

  test "缺權杖的直接登入事件不進入 API", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, "/sign_in")
    render_submit(view, :sign_in, %{tokens: %{access: "", refresh: "$refresh"}})
    refute_receive {ApiMock, {:sign_in, _tokens}}, 50
  end

  @tag sign_in: {:error, :already_signed_in}
  test "goes to the vehicles if already signed in", %{conn: conn} do
    view = submit_tokens(conn)

    assert_redirect(view, "/", 1000)
  end

  @tag sign_in: {:exit, :boom}
  @tag :capture_log
  test "reports a sign-in that exits instead of crashing the page", %{conn: conn} do
    view = submit_tokens(conn)

    eventually(fn -> assert render(view) =~ "Sign in failed, see the logs for details" end)
  end

  # A second sign-in would refresh with the refresh token the first one rotates out.
  @tag sign_in: {:held, :ok}
  test "ignores a submit while signing in", %{conn: conn, api: api} do
    view = submit_tokens(conn)

    render_submit(view, :sign_in, %{})
    refute_receive {ApiMock, {:sign_in, _tokens}}, 100

    send(api, :release_sign_in)
    assert_redirect(view, "/", 1000)
  end

  describe "端對端 Fleet 登入區域回應錯誤（經真實 Api 與 Finch adapter）" do
    for {status, body, expected_text} <- [
          {412, %{"error" => "secret-partner-upstream"},
           "Complete Partner registration in this Fleet region before signing in."},
          {421, %{"error" => "secret-region-upstream"},
           "These tokens are for a different Fleet region. Check TESLA_FLEET_REGION and authorize again."}
        ] do
      @tag :capture_log
      test "區域端點回傳 HTTP #{status} 時顯示專屬錯誤且不外露上游本文", %{
        conn: conn,
        test: name
      } do
        {:ok, _} = Application.ensure_all_started(:fuse)
        access = FleetJWT.build()
        refreshed = FleetJWT.build(%{"jti" => "refreshed-#{unquote(status)}"})
        auth_name = :"real_auth_#{name}"
        vehicles_name = :"real_vehicles_#{name}"
        api_name = :"real_api_#{name}"

        start_supervised!({AuthMock, name: auth_name, tokens: nil, pid: self()})
        start_supervised!({VehiclesMock, name: vehicles_name, pid: self()})

        start_supervised!(
          {Api,
           name: api_name, auth: {AuthMock, auth_name}, vehicles: {VehiclesMock, vehicles_name}}
        )

        conn = put_connect_params(conn, %{api: {Api, api_name}})

        with_mock Tesla.Adapter.Finch,
          call: fn %Tesla.Env{} = env, _opts ->
            case {env.method, URI.parse(env.url).path} do
              {:post, "/oauth2/v3/token"} ->
                {:ok,
                 %{
                   env
                   | status: 200,
                     headers: [],
                     body: %{
                       "access_token" => refreshed,
                       "refresh_token" => "rotated-refresh",
                       "expires_in" => 28_800
                     }
                 }}

              {:get, "/api/1/users/region"} ->
                {:ok,
                 %{env | status: unquote(status), headers: [], body: unquote(Macro.escape(body))}}
            end
          end do
          assert {:ok, view, _html} = live(conn, "/sign_in")

          view
          |> form("#tokens", tokens: %{access: access, refresh: "$refresh"})
          |> render_submit()

          eventually(fn ->
            assert has_element?(view, "#fleet-sign-in-error", unquote(expected_text))
          end)

          html = render(view)
          refute html =~ "secret-"
          refute html =~ access
          refute html =~ refreshed
          refute Api.signed_in?(api_name)
        end
      end
    end
  end
end
