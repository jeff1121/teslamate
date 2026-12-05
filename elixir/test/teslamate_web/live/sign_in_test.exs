defmodule TeslaMateWeb.SignInLiveTest do
  use TeslaMateWeb.ConnCase

  import TestHelper, only: [eventually: 1]

  alias TeslaApi.Config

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
    render_change(view, :validate, params)
    assert has_element?(view, "#tokens button[disabled]")
    render_submit(view, :sign_in, params)
    refute_receive {ApiMock, {:sign_in, _tokens}}, 50
  end

  defp submit_tokens(conn) do
    assert {:ok, view, _html} = live(conn, "/sign_in")

    render_change(view, :validate, %{tokens: %{access: "$access", refresh: "$refresh"}})
    render_submit(view, :sign_in, %{})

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
          %TeslaApi.Error{reason: :token_refresh, message: "redirected to https://example.com"}}
  test "names the cause if the tokens could not be checked", %{conn: conn} do
    view = submit_tokens(conn)

    eventually(fn ->
      assert render(view) =~ "Token refresh failed: redirected to https://example.com"
    end)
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
end
