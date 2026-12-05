defmodule TeslaMate.ApiTest do
  use TeslaMate.DataCase

  alias TeslaMate.Api
  alias TeslaMate.Auth.Tokens
  alias TeslaApi.{Config, Error}

  import Mock
  import ExUnit.CaptureLog, only: [with_log: 1]

  @access FleetJWT.build()
  @new_access FleetJWT.build(%{"jti" => "refreshed"})
  @renewed_access FleetJWT.build(%{"jti" => "renewed"})

  @token_url "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token"
  @region_url "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/users/region"

  # 官方 Fleet 的登入入口：貼入的存取權杖必須是 Fleet JWT。
  @sign_in_tokens %Tokens{access: @access, refresh: "$refresh"}

  def start_api(name, opts \\ []) do
    auth_name = :"auth_#{name}"
    vehicles_name = :"vehicles_#{name}"

    start_auth? = !!Keyword.get(opts, :start_auth, true)

    if start_auth? do
      tokens = Keyword.get(opts, :tokens)
      {:ok, _pid} = start_supervised({AuthMock, name: auth_name, tokens: tokens, pid: self()})
    end

    {:ok, _pid} = start_supervised({VehiclesMock, name: vehicles_name, pid: self()})

    opts =
      [
        {:name, name},
        {:vehicles, {VehiclesMock, vehicles_name}}
        | if(start_auth?, do: [auth: {AuthMock, auth_name}], else: [])
      ] ++ Keyword.take(opts, [:now])

    with {:ok, _} <- start_supervised({Api, opts}) do
      :ok
    end
  end

  # 可手動撥動的單調時鐘，用來驗證 30 秒的刷新冷卻。
  defp start_clock do
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    %{now: fn -> Agent.get(clock, & &1) end, clock: clock}
  end

  defp advance(%{clock: clock}, ms), do: Agent.update(clock, &(&1 + ms))

  defp vehicle_mock(pid) do
    {TeslaApi.Vehicle, [],
     [
       list: fn auth ->
         send(pid, {TeslaApi.Vehicle, {:list, auth}})
         {:ok, [%TeslaApi.Vehicle{}]}
       end,
       get: fn auth, id ->
         send(pid, {TeslaApi.Vehicle, {:get, auth, id}})
         {:ok, %TeslaApi.Vehicle{id: id}}
       end,
       get_with_state: fn auth, id, _opts ->
         send(pid, {TeslaApi.Vehicle, {:get_with_state, auth, id}})
         {:ok, %TeslaApi.Vehicle{id: id}}
       end
     ]}
  end

  # 只替換刷新；JWT 檢查維持真實的實作，所以刷新成功時要回傳合法的 Fleet JWT。
  defp auth_mock(pid) do
    {TeslaApi.Auth, [:passthrough],
     [
       refresh: fn
         %{token: "cannot_be_refreshed", refresh_token: "cannot_be_refreshed"} = auth ->
           send(pid, {TeslaApi.Auth, {:refresh, auth}})
           {:error, %TeslaApi.Error{reason: :induced_error, message: "foo"}}

         auth ->
           send(pid, {TeslaApi.Auth, {:refresh, auth}})

           {:ok,
            %TeslaApi.Auth{
              token: @new_access,
              refresh_token: "$new_refresh",
              expires_in: 10_000_000
            }}
       end
     ]}
  end

  # 區域確認另有 TeslaApi.User 的測試；這裡讓它放行，專注在 Api 的流程。
  defp user_mock do
    {TeslaApi.User, [], [verify_region: fn _auth -> :ok end]}
  end

  # 以真實的 %Tesla.Env{} 攔在 Finch adapter：刷新、區域與車輛端點各有回應。
  # `refresh:`、`region:` 可以是 {status, body}，或接收「第幾次呼叫」的函式；
  # `vehicles:` 可以是 {status, body}，或接收請求（%Tesla.Env{}）的函式。
  defp fleet_adapter(pid, opts \\ []) do
    calls = :counters.new(1, [])
    region_calls = :counters.new(1, [])

    refresh =
      Keyword.get(opts, :refresh, {
        200,
        %{
          "access_token" => @new_access,
          "refresh_token" => "$new_refresh",
          "expires_in" => 28_800
        }
      })

    region = Keyword.get(opts, :region, {200, region_body("na")})
    vehicles = Keyword.get(opts, :vehicles, {200, %{"response" => []}})

    {Tesla.Adapter.Finch, [],
     call: fn %Tesla.Env{} = env, _opts ->
       send(pid, {:request, env})

       {status, body} =
         case {env.method, URI.parse(env.url).path} do
           {:post, "/oauth2/v3/token"} ->
             :counters.add(calls, 1, 1)
             if is_function(refresh), do: refresh.(:counters.get(calls, 1)), else: refresh

           {:get, "/api/1/users/region"} ->
             :counters.add(region_calls, 1, 1)
             if is_function(region), do: region.(:counters.get(region_calls, 1)), else: region

           {:get, "/api/1/" <> _} ->
             if is_function(vehicles), do: vehicles.(env), else: vehicles
         end

       {:ok, %Tesla.Env{env | status: status, headers: [], body: body}}
     end}
  end

  defp token_response(access, refresh_token) do
    {200, %{"access_token" => access, "refresh_token" => refresh_token, "expires_in" => 28_800}}
  end

  # 讓前 n 個呼叫端都送出請求後才一起放行，確保每個請求都是以舊權杖發出、也都先拿到 401。
  defp barrier(n) do
    counter = :counters.new(1, [])

    fn ->
      :counters.add(counter, 1, 1)
      wait_until(fn -> :counters.get(counter, 1) >= n end)
    end
  end

  defp wait_until(fun, tries \\ 400) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        raise "等待逾時"

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end

  defp concurrently(n, fun) do
    1..n
    |> Task.async_stream(fn _ -> fun.() end, max_concurrency: n, timeout: 10_000)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp region_body(region) do
    %{
      "response" => %{
        "region" => region,
        "fleet_api_base_url" => "https://fleet-api.prd.#{region}.vn.cloud.tesla.com"
      }
    }
  end

  defp requests(acc \\ []) do
    receive do
      {:request, %Tesla.Env{} = env} -> requests([env | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp refresh_requests(requests), do: Enum.filter(requests, &(&1.url == @token_url))

  # 消化信箱中先前送出的 :refresh_auth，再回報截至目前為止的刷新請求。
  defp settle(name) do
    _ = :sys.get_state(name)
    requests()
  end

  @valid_tokens %Tokens{access: "$access", refresh: "$refresh"}

  setup do
    start_supervised!(TeslaMate.Vault)

    config = Application.fetch_env!(:teslamate, Config)

    Application.put_env(
      :teslamate,
      Config,
      Config.load!(&Map.get(%{"TESLA_FLEET_CLIENT_ID" => "fleet-client-id"}, &1))
    )

    on_exit(fn -> Application.put_env(:teslamate, Config, config) end)

    :ok
  end

  describe "sign in" do
    test "starts without tokens", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: nil)

        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.list_vehicles(name)
        assert {:error, :not_signed_in} = Api.get_vehicle(name, 0)
        assert {:error, :not_signed_in} = Api.get_vehicle_with_state(name, 0)

        refute_receive _
      end
    end

    test "starts if tokens are valid", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)

        assert_receive {TeslaApi.Auth,
                        {:refresh, %TeslaApi.Auth{refresh_token: "$refresh", token: "$access"}}}

        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert true == Api.signed_in?(name)

        refute_receive _
      end
    end

    @tag :capture_log
    test "uses the tokens from the database if the refresh fails", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok =
          start_api(name,
            tokens: %Tokens{access: "cannot_be_refreshed", refresh: "cannot_be_refreshed"}
          )

        assert_receive {TeslaApi.Auth,
                        {:refresh,
                         %TeslaApi.Auth{
                           refresh_token: "cannot_be_refreshed",
                           token: "cannot_be_refreshed"
                         }}}

        assert true == Api.signed_in?(name)

        refute_receive _
      end
    end

    test "allows sign in with API tokens", %{test: name} do
      with_mocks [auth_mock(self()), user_mock(), vehicle_mock(self())] do
        :ok = start_api(name, tokens: nil)

        assert false == Api.signed_in?(name)

        assert :ok = Api.sign_in(name, @sign_in_tokens)

        assert_receive {TeslaApi.Auth,
                        {:refresh, %TeslaApi.Auth{refresh_token: "$refresh", token: @access}}}

        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}
        assert_receive {VehiclesMock, :restart}
        assert true == Api.signed_in?(name)

        refute_receive _
      end
    end

    test "fails if already signed in", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)

        assert_receive {TeslaApi.Auth, {:refresh, %TeslaApi.Auth{}}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}
        assert true == Api.signed_in?(name)

        assert {:error, :already_signed_in} = Api.sign_in(name, @valid_tokens)

        refute_receive _
      end
    end

    @tag :capture_log
    test "fails if api returns error", %{test: name} do
      with_mock TeslaApi.Auth,
                [:passthrough],
                refresh: fn _tokens ->
                  {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
                end do
        :ok = start_api(name, start_auth: false)

        assert {:error, %TeslaApi.Error{reason: :unauthorized}} =
                 Api.sign_in(name, @sign_in_tokens)
      end
    end
  end

  describe "官方 Fleet 登入流程（攔在 Finch adapter）" do
    test "先刷新、保存旋轉後的權杖，再以新權杖確認區域，之後才登入", %{test: name} do
      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil)

        assert :ok = Api.sign_in(name, @sign_in_tokens)

        assert [refresh, region] = requests()

        assert refresh.method == :post
        assert refresh.url == @token_url
        assert Tesla.get_header(refresh, "content-type") == "application/x-www-form-urlencoded"

        assert URI.decode_query(refresh.body) == %{
                 "grant_type" => "refresh_token",
                 "client_id" => "fleet-client-id",
                 "refresh_token" => "$refresh"
               }

        assert region.method == :get
        assert region.url == @region_url
        assert Tesla.get_header(region, "Authorization") == "Bearer " <> @new_access

        assert_receive {AuthMock,
                        {:save,
                         %TeslaApi.Auth{
                           token: @new_access,
                           refresh_token: "$new_refresh",
                           region: "na"
                         }}}

        assert_receive {VehiclesMock, :restart}
        refute_received {AuthMock, :delete_tokens}
        assert true == Api.signed_in?(name)
      end
    end

    @tag :capture_log
    test "不是 Fleet 權杖時在送出任何請求前就拒絕，以穩定的 reason 回報，也不動到儲存的權杖", %{test: name} do
      cases = [
        {:invalid_tokens, "opaque-token"},
        {:invalid_tokens, "a.b.c"},
        {:missing_required_scope, FleetJWT.build(%{"scp" => ["openid", "offline_access"]})},
        {:incorrect_region, FleetJWT.build(%{"aud" => [FleetJWT.eu()], "ou_code" => "EU"})}
      ]

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil)

        for {reason, access} <- cases do
          assert {:error, %Error{reason: ^reason, message: message} = error} =
                   Api.sign_in(name, %Tokens{access: access, refresh: "$refresh"})

          # 訊息是不含權杖與 claims 的穩定代碼，不是寫死某個語系的文字。
          assert message =~ ~r/\A[a-z_]+\z/
          refute inspect(error) =~ access
        end

        assert [] == requests()
        refute_received {AuthMock, _}
        refute_received {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)
      end
    end

    @tag :capture_log
    test "缺少 Client ID 時，即使權杖不是 JWT 也先回報 :missing_client_id，不送出任何請求", %{test: name} do
      Application.put_env(:teslamate, Config, Config.load!(fn _ -> nil end))

      tokens = [
        "opaque-token",
        "a.b.c",
        FleetJWT.build(%{"scp" => ["openid"]}),
        FleetJWT.build(%{"aud" => [FleetJWT.eu()], "ou_code" => "EU"}),
        @access
      ]

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil)

        for access <- tokens do
          assert {:error, %Error{reason: :missing_client_id, message: "TESLA_FLEET_CLIENT_ID"}} =
                   Api.sign_in(name, %Tokens{access: access, refresh: "$refresh"})
        end

        assert [] == requests()
        refute_received {AuthMock, _}
        refute_received {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)
      end
    end

    for {label, reason, access} <- [
          {"缺少 vehicle_device_data 權限", :missing_required_scope,
           FleetJWT.build(%{"scp" => ["openid", "offline_access"], "jti" => "no-scope"})},
          {"aud 不是設定區域", :incorrect_region,
           FleetJWT.build(%{"aud" => [FleetJWT.eu()], "ou_code" => "EU", "jti" => "eu"})},
          {"不是 JWT", :invalid_tokens, "opaque-new-access-token"}
        ] do
      @tag :capture_log
      test "刷新後實際要用的新權杖#{label}時不放行：不查區域、不保存、不刪除", %{test: name} do
        access = unquote(access)
        reason = unquote(reason)

        refresh =
          {200,
           %{"access_token" => access, "refresh_token" => "$new_refresh", "expires_in" => 28_800}}

        with_mocks [fleet_adapter(self(), refresh: refresh)] do
          :ok = start_api(name, tokens: nil)

          assert {:error, %Error{reason: ^reason} = error} = Api.sign_in(name, @sign_in_tokens)

          # 只送出刷新請求；新權杖不合格，所以不會拿去問區域。
          assert [%Tesla.Env{url: @token_url}] = requests()

          for secret <- [access, "$new_refresh", "$refresh"] do
            refute inspect(error) =~ secret
          end

          refute_received {AuthMock, _}
          refute_received {VehiclesMock, :restart}
          assert false == Api.signed_in?(name)
        end
      end
    end

    @tag :capture_log
    test "區域不符時擋下登入，回報 :incorrect_region，且不保存、不刪除任何權杖", %{test: name} do
      stored = %Tokens{access: :error, refresh: :error}

      with_mocks [fleet_adapter(self(), region: {200, region_body("eu")})] do
        :ok = start_api(name, tokens: stored)

        assert {:error, %Error{reason: :incorrect_region, message: "region_mismatch"}} =
                 Api.sign_in(name, @sign_in_tokens)

        assert [%Tesla.Env{url: @token_url}, %Tesla.Env{url: @region_url}] = requests()

        # 新權杖沒有通過區域核對之前不寫入任何東西，崩潰後也不會留下被誤當成已驗證的資料。
        refute_received {AuthMock, _}
        refute_received {VehiclesMock, :restart}
        assert ^stored = AuthMock.get_tokens(:"auth_#{name}")

        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.list_vehicles(name)
      end
    end

    test "回應的地區代碼大小寫不同時仍相容", %{test: name} do
      region = {200, %{"response" => %{"region" => "NA", "fleet_api_base_url" => FleetJWT.na()}}}

      with_mocks [fleet_adapter(self(), region: region)] do
        :ok = start_api(name, tokens: nil)

        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{token: @new_access}}}
        assert true == Api.signed_in?(name)
      end
    end

    for {label, reason, response} <- [
          {"伺服器錯誤", :region_lookup, {503, %{}}},
          {"權杖被拒", :unauthorized, {401, %{}}},
          {"未完成 Partner 註冊", :partner_not_registered,
           {412, %{"error" => "partner not registered"}}},
          {"區域端點不符", :incorrect_region, {421, %{"error" => "wrong region"}}},
          {"被限流", :too_many_requests, {429, %{}}},
          {"回應格式不明", :region_lookup, {200, %{"response" => %{}}}}
        ] do
      @tag :capture_log
      test "區域查詢失敗（#{label}）無法確認時不放行，也不替換或刪除已儲存的權杖", %{test: name} do
        reason = unquote(reason)
        stored = %Tokens{access: :error, refresh: :error}

        with_mocks [fleet_adapter(self(), region: unquote(Macro.escape(response)))] do
          :ok = start_api(name, tokens: stored)

          assert {:error, %Error{reason: ^reason}} = Api.sign_in(name, @sign_in_tokens)

          assert [%Tesla.Env{url: @token_url}, %Tesla.Env{url: @region_url}] = requests()

          refute_received {AuthMock, _}
          refute_received {VehiclesMock, :restart}
          assert ^stored = AuthMock.get_tokens(:"auth_#{name}")
          assert false == Api.signed_in?(name)
        end
      end
    end

    @tag :capture_log
    test "區域不符被擋下之後，仍可重新登入", %{test: name} do
      region = fn
        1 -> {200, region_body("eu")}
        _ -> {200, region_body("na")}
      end

      with_mocks [fleet_adapter(self(), region: region)] do
        :ok = start_api(name, tokens: nil)

        assert {:error, %Error{reason: :incorrect_region}} = Api.sign_in(name, @sign_in_tokens)
        assert :ok = Api.sign_in(name, @sign_in_tokens)

        assert_receive {AuthMock, {:save, %TeslaApi.Auth{token: @new_access}}}
        refute_received {AuthMock, :delete_tokens}
        assert true == Api.signed_in?(name)
      end
    end

    @tag :capture_log
    test "刷新被拒時不查區域、不保存", %{test: name} do
      refresh = {400, %{"error" => "invalid_grant"}}

      with_mocks [fleet_adapter(self(), refresh: refresh)] do
        :ok = start_api(name, tokens: nil)

        assert {:error, %Error{reason: :invalid_tokens}} = Api.sign_in(name, @sign_in_tokens)

        assert [%Tesla.Env{url: @token_url}] = requests()
        refute_received {AuthMock, _}
        assert false == Api.signed_in?(name)
      end
    end

    for {label, region} <- [{"成功", "na"}, {"區域不符", "eu"}] do
      test "偵錯層級的日誌與錯誤不含任何權杖（#{label}）", %{test: name} do
        level = Logger.level()
        Logger.configure(level: :debug)
        on_exit(fn -> Logger.configure(level: level) end)

        {result, log} =
          with_log(fn ->
            with_mocks [fleet_adapter(self(), region: {200, region_body(unquote(region))})] do
              :ok = start_api(name, tokens: nil)
              Api.sign_in(name, @sign_in_tokens)
            end
          end)

        assert log =~ "-> 200"

        for secret <- [@access, @new_access, "$refresh", "$new_refresh"] do
          refute log =~ secret
          refute inspect(result) =~ secret
        end
      end
    end
  end

  describe "sign out" do
    test "deletes the tokens and restarts the vehicles", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)

        assert_receive {TeslaApi.Auth, {:refresh, %TeslaApi.Auth{}}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}
        assert true == Api.signed_in?(name)

        assert :ok = Api.sign_out(name)

        assert_receive {AuthMock, :delete_tokens}
        assert_receive {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)

        refute_receive _
      end
    end

    test "fails if not signed in", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: nil)

        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.sign_out(name)

        refute_receive _
      end
    end

    @tag :capture_log
    test "登出後清掉權杖，已排定的刷新不再打到上游，並可重新登入", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()
        assert_receive {VehiclesMock, :restart}

        assert :ok = Api.sign_out(name)

        assert_receive {AuthMock, :delete_tokens}
        assert_receive {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.get_vehicle(name, 1)

        advance(clock, :timer.minutes(10))
        send(name, :refresh_auth)
        assert [] == settle(name)

        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert true == Api.signed_in?(name)
      end
    end
  end

  describe "refresh" do
    test "refreshes tokens once the cooldown has passed", %{test: name} do
      clock = start_clock()

      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens, now: clock.now)

        assert_receive {TeslaApi.Auth, {:refresh, %TeslaApi.Auth{}}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}
        assert true == Api.signed_in?(name)

        advance(clock, :timer.seconds(30))
        send(name, :refresh_auth)

        assert_receive {TeslaApi.Auth, {:refresh, %TeslaApi.Auth{}}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        refute_receive _
      end
    end

    test "啟動時的刷新也算數：30 秒內的 :refresh_auth 不再打上游", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: @valid_tokens, now: clock.now)
        assert [%Tesla.Env{url: @token_url} = refresh] = requests()

        assert URI.decode_query(refresh.body) == %{
                 "grant_type" => "refresh_token",
                 "client_id" => "fleet-client-id",
                 "refresh_token" => "$refresh"
               }

        for _ <- 1..5, do: send(name, :refresh_auth)
        advance(clock, :timer.seconds(30) - 1)
        for _ <- 1..5, do: send(name, :refresh_auth)

        assert [] == settle(name)
        assert true == Api.signed_in?(name)
      end
    end

    test "冷卻期一過，一波 :refresh_auth 只換一次權杖", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(30))
        for _ <- 1..10, do: send(name, :refresh_auth)

        assert [%Tesla.Env{url: @token_url} = refresh] = settle(name)

        # 以前一輪旋轉出來的刷新權杖發出。
        assert URI.decode_query(refresh.body)["refresh_token"] == "$new_refresh"
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}
      end
    end

    for n <- [6, 12] do
      test "#{n} 台車同一批收到 401，刷新成功後仍保持登入，且只換一次權杖", %{test: name} do
        n = unquote(n)
        clock = start_clock()

        refresh = fn
          1 -> token_response(@new_access, "$new_refresh")
          _ -> token_response(@renewed_access, "$renewed_refresh")
        end

        # 舊權杖一律回 401（等到 n 個請求都到齊才一起回），新權杖回 200。
        gate = barrier(n)

        vehicles = fn env ->
          case Tesla.get_header(env, "Authorization") do
            "Bearer " <> @renewed_access ->
              {200, %{"response" => []}}

            _expired ->
              gate.()
              {401, %{}}
          end
        end

        with_mocks [fleet_adapter(self(), refresh: refresh, vehicles: vehicles)] do
          :ok = start_api(name, tokens: nil, now: clock.now)
          assert :ok = Api.sign_in(name, @sign_in_tokens)
          assert [_refresh, _region] = requests()

          # 登入時剛換過一次；冷卻期過了才會再換。
          advance(clock, :timer.seconds(31))

          results = concurrently(n, fn -> Api.list_vehicles(name) end)

          assert results == List.duplicate({:error, :unauthorized}, n)

          assert [%Tesla.Env{} = refresh] = name |> settle() |> refresh_requests()
          assert URI.decode_query(refresh.body)["refresh_token"] == "$new_refresh"

          assert true == Api.signed_in?(name)
          assert :ok = :fuse.ask(:"#{name}.unauthorized", :sync)

          # 之後的請求改用刷新後的新權杖。
          assert {:ok, []} = Api.list_vehicles(name)
          assert [%Tesla.Env{} = request] = requests()
          assert Tesla.get_header(request, "Authorization") == "Bearer " <> @renewed_access
        end
      end
    end

    @tag :capture_log
    test "同一批 401 遇到刷新失敗，也只算一個失敗週期：仍保持登入，上游只被打一次", %{test: name} do
      n = 8
      clock = start_clock()

      refresh = fn
        1 -> token_response(@new_access, "$new_refresh")
        _ -> {500, %{"error" => "server_error"}}
      end

      gate = barrier(n)

      vehicles = fn _env ->
        gate.()
        {401, %{}}
      end

      with_mocks [fleet_adapter(self(), refresh: refresh, vehicles: vehicles)] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(31))

        results = concurrently(n, fn -> Api.list_vehicles(name) end)

        assert results == List.duplicate({:error, :unauthorized}, n)
        assert [%Tesla.Env{url: @token_url}] = name |> settle() |> refresh_requests()

        assert true == Api.signed_in?(name)
        assert :ok = :fuse.ask(:"#{name}.unauthorized", :sync)

        retry_in = name |> :sys.get_state() |> Map.fetch!(:refresh_timer) |> Process.read_timer()
        assert retry_in in (:timer.minutes(5) - 5_000)..:timer.minutes(5)
      end
    end

    @tag :capture_log
    test "彼此獨立的失敗週期累積起來仍會登出；退避期間的 401 不再打到上游", %{test: name} do
      clock = start_clock()

      refresh = fn
        1 -> token_response(@new_access, "$new_refresh")
        _ -> {500, %{"error" => "server_error"}}
      end

      with_mocks [fleet_adapter(self(), refresh: refresh, vehicles: {401, %{}})] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        # 每個週期相隔 31 秒：都算獨立的失敗，但全都落在第一次失敗後的 5 分鐘退避內。
        for _ <- 1..5 do
          advance(clock, :timer.seconds(31))
          assert {:error, :unauthorized} = Api.list_vehicles(name)
        end

        assert true == Api.signed_in?(name)
        assert [%Tesla.Env{url: @token_url}] = name |> settle() |> refresh_requests()

        advance(clock, :timer.seconds(31))
        assert {:error, :not_signed_in} = Api.list_vehicles(name)

        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.get_vehicle(name, 1)
        assert [] == settle(name) |> refresh_requests()
      end
    end

    @tag :capture_log
    test "權杖已經換新後才處理的舊 401 屬於前一個週期：不計入失敗、不再通知刷新", %{test: name} do
      test_pid = self()
      clock = start_clock()

      refresh = fn
        1 -> token_response(@new_access, "$new_refresh")
        2 -> token_response(@renewed_access, "$renewed_refresh")
        _ -> {500, %{"error" => "server_error"}}
      end

      vehicles = fn env ->
        case Tesla.get_header(env, "Authorization") do
          "Bearer " <> @new_access ->
            # 舊權杖的請求：等權杖換新之後才送回 401。
            send(test_pid, {:in_flight, self()})

            receive do
              :release -> {401, %{}}
            after
              5_000 -> raise "沒有放行"
            end

          _renewed ->
            {401, %{}}
        end
      end

      with_mocks [fleet_adapter(self(), refresh: refresh, vehicles: vehicles)] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(31))
        task = Task.async(fn -> Api.list_vehicles(name) end)
        assert_receive {:in_flight, task_pid}

        # 在舊請求回來之前，權杖已經換新。
        send(name, :refresh_auth)
        assert [%Tesla.Env{url: @token_url}] = name |> settle() |> refresh_requests()

        # 冷卻與時間窗都過了：若這則 401 被當成新的失敗，就會計數並再通知刷新。
        advance(clock, :timer.seconds(31))
        send(task_pid, :release)

        assert {:error, :unauthorized} = Task.await(task)
        assert [] == name |> settle() |> refresh_requests()

        # 舊 401 不佔名額：之後仍可承受 5 個獨立週期，第 6 個才登出。
        for _ <- 1..5 do
          advance(clock, :timer.seconds(31))
          assert {:error, :unauthorized} = Api.list_vehicles(name)
        end

        assert true == Api.signed_in?(name)

        advance(clock, :timer.seconds(31))
        assert {:error, :not_signed_in} = Api.list_vehicles(name)
      end
    end

    @tag :capture_log
    test "刷新失敗進入 5 分鐘退避：與上次成功的時間分開，之後的事件都不再打上游", %{test: name} do
      clock = start_clock()

      refresh = fn
        1 ->
          token_response(@new_access, "$new_refresh")

        _ ->
          # 這次刷新耗時 60 秒：退避要從失敗發生的當下起算。
          advance(clock, :timer.seconds(60))
          {500, %{"error" => "server_error"}}
      end

      with_mocks [fleet_adapter(self(), refresh: refresh)] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(31))
        for _ <- 1..5, do: send(name, :refresh_auth)
        assert [%Tesla.Env{url: @token_url}] = settle(name)

        # 失敗不是成功：上次成功仍是登入的那一刻，退避從失敗後（91 秒）起算 5 分鐘。
        assert %{last_success_at: 0, backoff_until: 391_000} = :sys.get_state(name)

        # 排隊的事件、冷卻（30 秒）過後的事件，直到退避的最後一毫秒前都不打上游。
        for ms <- [0, :timer.seconds(60), :timer.seconds(60), :timer.seconds(179) + 999] do
          advance(clock, ms)
          for _ <- 1..3, do: send(name, :refresh_auth)
          assert [] == settle(name)
        end

        assert true == Api.signed_in?(name)

        # 退避一滿就放行一次。
        advance(clock, 1)
        for _ <- 1..3, do: send(name, :refresh_auth)
        assert [%Tesla.Env{url: @token_url}] = settle(name)
      end
    end

    @tag :capture_log
    test "啟動時刷新失敗同樣進入退避，仍以儲存的權杖保持登入", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self(), refresh: {500, %{"error" => "server_error"}})] do
        :ok = start_api(name, tokens: @valid_tokens, now: clock.now)
        assert [%Tesla.Env{url: @token_url}] = requests()
        assert true == Api.signed_in?(name)
        assert %{last_success_at: nil} = :sys.get_state(name)

        advance(clock, :timer.minutes(5) - 1)
        for _ <- 1..3, do: send(name, :refresh_auth)
        assert [] == settle(name)

        advance(clock, 1)
        for _ <- 1..3, do: send(name, :refresh_auth)
        assert [%Tesla.Env{url: @token_url}] = settle(name)
      end
    end

    test "登入後的 API 請求使用刷新後的新權杖", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        assert {:ok, []} = Api.list_vehicles(name)
        assert [%Tesla.Env{} = request] = requests()
        assert Tesla.get_header(request, "Authorization") == "Bearer " <> @new_access
      end
    end
  end

  describe "Vehicle API" do
    test "get_vehicle/1", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)
        assert_receive {TeslaApi.Auth, {:refresh, _}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert {:ok, %TeslaApi.Vehicle{id: 0}} = Api.get_vehicle(name, 0)
        assert_receive {TeslaApi.Vehicle, {:get, %TeslaApi.Auth{}, 0}}

        refute_receive _
      end
    end

    test "get_vehicle_with_state/1", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)
        assert_receive {TeslaApi.Auth, {:refresh, _}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert {:ok, %TeslaApi.Vehicle{id: 0}} = Api.get_vehicle_with_state(name, 0)
        assert_receive {TeslaApi.Vehicle, {:get_with_state, %TeslaApi.Auth{}, 0}}

        refute_receive _
      end
    end

    test "list_vehicles/0", %{test: name} do
      with_mocks [auth_mock(self()), vehicle_mock(self())] do
        :ok = start_api(name, tokens: @valid_tokens)
        assert_receive {TeslaApi.Auth, {:refresh, _}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert {:ok, [%TeslaApi.Vehicle{}]} = Api.list_vehicles(name)
        assert_receive {TeslaApi.Vehicle, {:list, %TeslaApi.Auth{}}}

        refute_receive _
      end
    end

    test "重載車輛清單不另查在線車輛資料", %{test: name} do
      vin = "5YJ3E1EA7KF000001"
      online = %{"id" => 32, "vehicle_id" => 45, "vin" => vin, "state" => "online"}

      response = fn %Tesla.Env{url: url} ->
        case URI.parse(url).path do
          "/api/1/vehicles" -> {200, %{"response" => [online]}}
          _other -> {200, %{"response" => online}}
        end
      end

      with_mocks [fleet_adapter(self(), vehicles: response)] do
        :ok = start_api(name, tokens: @valid_tokens)
        assert_receive {:request, %Tesla.Env{method: :post}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert {:ok, [%TeslaApi.Vehicle{vin: ^vin}]} = Api.list_vehicles(name)
        assert_receive {:request, %Tesla.Env{method: :get, url: url}}
        assert URI.parse(url).path == "/api/1/vehicles"

        receive do
          {:request, %Tesla.Env{method: :get}} -> flunk("重載清單不應另送車輛資料請求")
        after
          0 -> :ok
        end
      end
    end

    test "啟動時僅以 VIN 預載在線車輛一次", %{test: name} do
      online_vin = "5YJ3E1EA7KF000001"
      asleep_vin = "5YJ3E1EA7KF000002"
      online = %{"id" => 32, "vehicle_id" => 45, "vin" => online_vin, "state" => "online"}
      asleep = %{"id" => 33, "vehicle_id" => 46, "vin" => asleep_vin, "state" => "asleep"}
      list_path = "/api/1/vehicles"
      data_path = "#{list_path}/#{online_vin}/vehicle_data"

      response = fn %Tesla.Env{url: url} ->
        case URI.parse(url).path do
          ^list_path -> {200, %{"response" => [online, asleep]}}
          ^data_path -> {200, %{"response" => %{"charge_state" => %{"battery_level" => 42}}}}
          _other -> {404, %{"error" => "not_found"}}
        end
      end

      with_mocks [fleet_adapter(self(), vehicles: response)] do
        :ok = start_api(name, tokens: @valid_tokens)
        assert_receive {:request, %Tesla.Env{method: :post}}
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{}}}

        assert {:ok,
                [
                  %TeslaApi.Vehicle{vin: ^online_vin, charge_state: %{battery_level: 42}},
                  %TeslaApi.Vehicle{vin: ^asleep_vin, charge_state: nil}
                ]} = Api.list_vehicles_for_startup(name)

        for expected <- [list_path, data_path] do
          assert_receive {:request, %Tesla.Env{method: :get, url: url}}
          assert URI.parse(url).path == expected
        end

        receive do
          {:request, %Tesla.Env{method: :get}} -> flunk("不得預載休眠車輛或重複預載")
        after
          0 -> :ok
        end
      end
    end

    @tag :capture_log
    test "signs out if the API repeatedly returns a 401 response", %{test: name} do
      parent_pid = self()
      clock = start_clock()

      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           list: fn _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end,
           get: fn _, _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end,
           get_with_state: fn _, _, _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end
         ]}

      auth_mock =
        {TeslaApi.Auth, [:passthrough],
         [
           refresh: fn
             %TeslaApi.Auth{token: @access} ->
               auth = %TeslaApi.Auth{
                 token: @new_access,
                 refresh_token: "$new_refresh",
                 expires_in: 10_000_000
               }

               {:ok, auth}

             auth ->
               send(parent_pid, {TeslaApi.Auth, {:refresh, auth}})
               {:error, %TeslaApi.Error{reason: :induced_error, message: "foo"}}
           end
         ]}

      with_mocks [auth_mock, user_mock(), vehicle_mock] do
        :ok = start_api(name, start_auth: false, now: clock.now)

        refute_receive _

        for api_fn <- [
              fn -> Api.list_vehicles(name) end,
              fn -> Api.get_vehicle(name, 0) end,
              fn -> Api.get_vehicle_with_state(name, 0) end
            ] do
          # Sign in …
          assert :ok = Api.sign_in(name, %Tokens{access: @access, refresh: "$refresh"})

          # retry until the fuse metls and we're signed out
          assert :ok ==
                   Enum.reduce_while(1..10, nil, fn _, _ ->
                     # 每一輪都要等刷新失敗後的退避期過了，401 才會再次觸發刷新。
                     advance(clock, :timer.minutes(5))

                     case api_fn.() do
                       {:error, :unauthorized} ->
                         assert_receive {TeslaApi.Auth, {:refresh, _}}
                         # 等刷新處理完（含計入冷卻），再撥動時鐘。
                         _ = :sys.get_state(name)
                         {:cont, nil}

                       {:error, :not_signed_in} ->
                         {:halt, :ok}
                     end
                   end)
        end
      end
    end

    test "returns :not_signed_in if Api GenServer is not found", %{test: name} do
      assert {:error, :not_signed_in} = Api.list_vehicles(name)
    end

    test "handles unknown messages gracefully", %{test: name} do
      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           list: fn _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end,
           get: fn _, _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end,
           get_with_state: fn _, _, _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end
         ]}

      with_mocks [auth_mock(self()), vehicle_mock] do
        :ok = start_api(name, start_auth: false)

        true =
          name
          |> Process.whereis()
          |> Process.link()

        send(name, :boom)

        refute_receive _
      end
    end

    @tag :capture_log
    test ":vehicle_not_found", %{test: name} do
      api_error = %TeslaApi.Error{reason: :vehicle_not_found, env: %Tesla.Env{}}

      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           get: fn _auth, _id -> {:error, api_error} end,
           get_with_state: fn _auth, _id, _opts -> {:error, api_error} end
         ]}

      with_mocks [auth_mock(self()), user_mock(), vehicle_mock] do
        :ok = start_api(name, start_auth: false)

        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert {:error, :vehicle_not_found} = Api.get_vehicle(name, 0)
        assert {:error, :vehicle_not_found} = Api.get_vehicle_with_state(name, 0)
      end
    end

    @tag :capture_log
    test ":too_many_requests carries the retry-after seconds", %{test: name} do
      api_error = %TeslaApi.Error{reason: :too_many_requests, message: 300}

      # 帶有回應的錯誤不能走一般的錯誤路徑，否則 retry-after 的秒數會遺失。
      api_error_with_env = %TeslaApi.Error{
        reason: :too_many_requests,
        message: 42,
        env: %Tesla.Env{status: 429, body: ""}
      }

      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           list: fn _auth -> {:error, api_error_with_env} end,
           get: fn _auth, _id -> {:error, api_error} end,
           get_with_state: fn _auth, _id, _opts -> {:error, api_error} end
         ]}

      with_mocks [auth_mock(self()), user_mock(), vehicle_mock] do
        :ok = start_api(name, start_auth: false)

        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert {:error, :too_many_requests, 300} = Api.get_vehicle(name, 0)
        assert {:error, :too_many_requests, 300} = Api.get_vehicle_with_state(name, 0)
        assert {:error, :too_many_requests, 42} = Api.list_vehicles(name)
      end
    end

    @tag :capture_log
    test "other error with Env", %{test: name} do
      api_error = %TeslaApi.Error{
        reason: :unknown,
        message: "",
        env: %Tesla.Env{status: 503, body: %{"error" => "secret-upstream-text"}}
      }

      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           list: fn _auth -> {:error, api_error} end,
           get: fn _auth, _id -> {:error, api_error} end,
           get_with_state: fn _auth, _id, _opts -> {:error, api_error} end
         ]}

      with_mocks [auth_mock(self()), user_mock(), vehicle_mock] do
        :ok = start_api(name, start_auth: false)

        assert :ok = Api.sign_in(name, @sign_in_tokens)

        {results, log} =
          with_log(fn ->
            [
              Api.list_vehicles(name),
              Api.get_vehicle(name, 0),
              Api.get_vehicle_with_state(name, 0)
            ]
          end)

        assert results == List.duplicate({:error, :unknown}, 3)

        # 只記錄狀態碼與原因，不記錄上游回應本文。
        assert log =~ "503"
        refute log =~ "secret-upstream-text"
      end
    end

    @tag :capture_log
    test "other error without Env", %{test: name} do
      api_error = %TeslaApi.Error{reason: :closed, message: "foo"}

      vehicle_mock =
        {TeslaApi.Vehicle, [],
         [
           list: fn _auth -> {:error, api_error} end,
           get: fn _auth, _id -> {:error, api_error} end,
           get_with_state: fn _auth, _id, _opts -> {:error, api_error} end
         ]}

      with_mocks [auth_mock(self()), user_mock(), vehicle_mock] do
        :ok = start_api(name, start_auth: false)

        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert {:error, :closed} = Api.list_vehicles(name)
        assert {:error, :closed} = Api.get_vehicle(name, 0)
        assert {:error, :closed} = Api.get_vehicle_with_state(name, 0)
      end
    end
  end
end
