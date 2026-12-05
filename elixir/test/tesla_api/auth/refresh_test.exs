defmodule TeslaApi.Auth.RefreshTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mock

  alias TeslaApi.{Auth, Config, Error}

  @auth %Auth{token: "access-token", refresh_token: "refresh-token"}

  setup do
    config = Application.fetch_env!(:teslamate, Config)
    configure_fleet(%{"TESLA_FLEET_CLIENT_ID" => "fleet-client-id"})
    on_exit(fn -> Application.put_env(:teslamate, Config, config) end)
  end

  defp configure_fleet(env) do
    Application.put_env(:teslamate, Config, Config.load!(&Map.get(env, &1)))
  end

  defp adapter_mock(pid, response) do
    {Tesla.Adapter.Finch, [],
     call: fn %Tesla.Env{} = env, _opts ->
       send(pid, {:request, env})

       case response do
         {:error, _reason} = error -> error
         fields -> {:ok, struct(env, Keyword.merge([headers: []], fields))}
       end
     end}
  end

  # Returns the result and the log of one refresh against the given response.
  defp refresh(response) do
    with_mocks [adapter_mock(self(), response)] do
      with_log(fn -> Auth.refresh(@auth) end)
    end
  end

  describe "a successful response" do
    test "returns the new tokens" do
      body = %{
        "access_token" => "access",
        "refresh_token" => "new-refresh",
        "expires_in" => 28_800
      }

      assert {{:ok, %Auth{token: "access", refresh_token: "new-refresh", expires_in: 28_800}}, _} =
               refresh(status: 200, body: body)
    end

    test "從新的 Fleet 權杖帶出 scopes、audience 與 region" do
      body = %{"access_token" => FleetJWT.build(), "expires_in" => 28_800}

      assert {{:ok, %Auth{} = auth}, _} = refresh(status: 200, body: body)

      assert auth.scopes == ["openid", "offline_access", "vehicle_device_data"]
      assert FleetJWT.na() in auth.audience
      assert auth.region == "na"
    end

    test "不是 JWT 的新權杖不會讓刷新失敗，推導欄位留空" do
      body = %{"access_token" => "opaque-access", "expires_in" => 28_800}

      assert {{:ok, %Auth{scopes: [], audience: [], region: nil}}, _} =
               refresh(status: 200, body: body)
    end

    test "回應是真正的 JSON 位元組（含 content-type）時也能解開" do
      body = Jason.encode!(%{"access_token" => "access", "expires_in" => 60})
      headers = [{"content-type", "application/json; charset=utf-8"}]

      assert {{:ok, %Auth{token: "access", expires_in: 60}}, _} =
               refresh(status: 200, headers: headers, body: body)
    end

    # RFC 6749 §6
    test "keeps the current refresh token if the response brings no new one" do
      for body <- [
            %{"access_token" => "access", "expires_in" => 28_800},
            %{"access_token" => "access", "refresh_token" => nil, "expires_in" => 28_800},
            %{"access_token" => "access", "refresh_token" => "", "expires_in" => 28_800},
            %{"access_token" => "access", "refresh_token" => "   ", "expires_in" => 28_800},
            %{"access_token" => "access", "refresh_token" => 123, "expires_in" => 28_800},
            %{"access_token" => "access", "refresh_token" => [], "expires_in" => 28_800}
          ] do
        assert {{:ok, %Auth{token: "access", refresh_token: "refresh-token"}}, _} =
                 refresh(status: 200, body: body)
      end
    end

    test "without an access token or its lifetime is an invalid response" do
      for response <- [
            [status: 200, body: %{"expires_in" => 28_800}],
            [status: 200, body: %{"access_token" => "", "expires_in" => 28_800}],
            [status: 200, body: %{"access_token" => "   ", "expires_in" => 28_800}],
            [status: 200, body: %{"access_token" => "access"}],
            [status: 200, body: %{"access_token" => "access", "expires_in" => 0}],
            [status: 200, body: %{"access_token" => "access", "expires_in" => -60}],
            [status: 200, headers: [{"content-type", "text/html"}], body: "<html></html>"],
            [status: 200, headers: [{"content-type", "application/json"}], body: "<html>"]
          ] do
        assert {{:error, %Error{reason: :token_refresh, message: "invalid token response"}}, _} =
                 refresh(response)
      end
    end
  end

  describe "rejected tokens" do
    test "login_required, which Tesla answers for an expired or cycled-out refresh token" do
      body = %{
        "error" => "login_required",
        "error_description" => "The refresh_token is invalid."
      }

      assert {{:error, %Error{reason: :invalid_tokens} = error}, _} =
               refresh(status: 401, body: body)

      assert error.message == "login_required"
    end

    test "invalid_grant" do
      assert {{:error, %Error{reason: :invalid_tokens, message: "invalid_grant"}}, _} =
               refresh(status: 400, body: %{"error" => "invalid_grant"})
    end
  end

  describe "any other failure names its cause" do
    test "another OAuth error, also in a 200" do
      body = %{"error" => "invalid_client", "error_description" => "Unknown client."}

      for status <- [401, 200] do
        assert {{:error, %Error{reason: :token_refresh, message: "invalid_client"}}, _} =
                 refresh(status: status, body: body)
      end
    end

    # The token endpoint answers directly (RFC 6749 §5.1). Following a redirect
    # would resend the refresh token in the request body to the redirect target.
    test "a redirect is not followed" do
      assert {{:error, %Error{reason: :token_refresh}}, _} =
               refresh(status: 302, headers: [{"location", "https://example.com/token"}])

      assert_received {:request, _}
      refute_received {:request, _}
    end

    test "重導 URL 的任意路徑、帳密、查詢參數和片段不進入錯誤或日誌" do
      locations = [
        "https://user:marker@example.com/arbitrary-marker?refresh_token=marker#marker",
        "/arbitrary-marker"
      ]

      for location <- locations do
        assert {{:error, %Error{reason: :token_refresh, message: "HTTP 302"} = error}, log} =
                 refresh(status: 302, headers: [{"location", location}])

        assert Tesla.get_headers(error.env, "location") == ["[redacted]"]
        refute inspect(error) =~ "marker"
        refute log =~ "marker"
      end
    end

    test "a redirect without a location names the status" do
      assert {{:error, %Error{reason: :token_refresh, message: "HTTP 307"}}, _} =
               refresh(status: 307, headers: [])
    end

    test "a redirect is logged as a failed request" do
      {_result, log} = refresh(status: 302, headers: [{"location", "https://example.com/token"}])

      assert log =~ "-> 302"
    end

    test "a server error" do
      assert {{:error, %Error{reason: :token_refresh, message: "HTTP 503"}}, _} =
               refresh(status: 503, body: "")
    end

    test "a transport error" do
      assert {{:error, %Error{reason: :token_refresh, message: "timeout"}}, _} =
               refresh({:error, %Mint.TransportError{reason: :timeout}})
    end
  end

  test "keeps the tokens out of the log, even on the debug level" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    body = %{"access_token" => "new-access", "refresh_token" => "new-refresh", "expires_in" => 1}

    assert {{:ok, %Auth{}}, log} = refresh(status: 200, body: body)

    assert log =~ "-> 200"

    for token <- ["refresh-token", "new-access", "new-refresh"] do
      refute log =~ token
    end
  end

  test "刷新請求使用設定的認證主機、權杖路徑及 Client ID" do
    configure_fleet(%{
      "TESLA_AUTH_HOST" => "https://auth.example",
      "TESLA_AUTH_PATH" => "/custom/oauth/",
      "TESLA_FLEET_CLIENT_ID" => "configured-client"
    })

    assert {{:ok, %Auth{}}, _log} =
             refresh(status: 200, body: %{"access_token" => "access", "expires_in" => 60})

    assert_received {:request, %Tesla.Env{url: "https://auth.example/custom/oauth/token"} = env}
    assert URI.decode_query(env.body)["client_id"] == "configured-client"
  end

  describe "官方第三方刷新表單" do
    setup do
      body = %{"access_token" => "access", "expires_in" => 60}
      assert {{:ok, %Auth{}}, _log} = refresh(status: 200, body: body)
      assert_received {:request, %Tesla.Env{} = env}
      %{env: env}
    end

    test "以預設的 Fleet 權杖端點發出 POST", %{env: env} do
      assert env.method == :post
      assert env.url == "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token"
    end

    test "內容類型是 application/x-www-form-urlencoded", %{env: env} do
      assert Tesla.get_header(env, "content-type") == "application/x-www-form-urlencoded"
    end

    test "表單只有 grant_type、client_id、refresh_token 三個欄位", %{env: env} do
      assert URI.decode_query(env.body) == %{
               "grant_type" => "refresh_token",
               "client_id" => "fleet-client-id",
               "refresh_token" => "refresh-token"
             }
    end

    test "不帶 scope 與 client_secret", %{env: env} do
      form = URI.decode_query(env.body)

      refute Map.has_key?(form, "scope")
      refute Map.has_key?(form, "client_secret")
    end

    test "要求 JSON 回應，且不送瀏覽器用的 Accept 標頭", %{env: env} do
      assert Tesla.get_header(env, "accept") == "application/json"
      assert Tesla.get_header(env, "accept-language") == nil
    end
  end

  test "缺少 Client ID 時拒絕刷新，不向上游傳送權杖" do
    configure_fleet(%{})

    assert {{:error, %Error{reason: :missing_client_id, message: "TESLA_FLEET_CLIENT_ID"}}, _log} =
             refresh(status: 503, body: "")

    refute_received {:request, _}
  end

  test "上游錯誤即使回傳憑證，也不出現在錯誤內容與日誌" do
    body = %{"error" => "invalid_grant", "error_description" => "refresh-token"}

    assert {{:error, %Error{reason: :invalid_tokens, env: env} = error}, log} =
             refresh(status: 400, body: body)

    refute inspect(env) =~ "refresh-token"
    refute inspect(error) =~ "refresh-token"
    refute log =~ "refresh-token"
  end

  # The logger sits next to the adapter, after the JSON middleware, so a body
  # that fails to decode never reaches the log line.
  test "keeps the tokens of a malformed token response out of the log and the error" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    body = ~s({"access_token":"secret-access","refresh_token":"secret-refresh")

    assert {{:error, %Error{message: "invalid token response"} = error}, log} =
             refresh(status: 200, headers: [{"content-type", "application/json"}], body: body)

    assert log =~ "-> 200"
    refute log =~ "secret"
    refute inspect(error) =~ "secret"
  end
end
