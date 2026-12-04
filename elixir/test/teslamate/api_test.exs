defmodule TeslaMate.ApiTest do
  use TeslaMate.DataCase

  alias TeslaMate.Api
  alias TeslaMate.Auth.Tokens
  alias TeslaApi.{Config, Error}

  import Mock
  import ExUnit.CaptureLog, only: [with_log: 1]

  @access FleetJWT.build()
  @new_access FleetJWT.build(%{"jti" => "refreshed"})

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
       get_with_state: fn auth, id ->
         send(pid, {TeslaApi.Vehicle, {:get_with_state, auth, id}})
         {:ok, %TeslaApi.Vehicle{id: id}}
       end
     ]}
  end

  # 只替換刷新；JWT 檢查維持真實的實作。
  defp auth_mock(pid) do
    {TeslaApi.Auth, [:passthrough],
     [
       refresh: fn
         %{token: "cannot_be_refreshed", refresh_token: "cannot_be_refreshed"} = auth ->
           send(pid, {TeslaApi.Auth, {:refresh, auth}})
           {:error, %TeslaApi.Error{reason: :induced_error, message: "foo"}}

         auth ->
           send(pid, {TeslaApi.Auth, {:refresh, auth}})
           {:ok, %TeslaApi.Auth{token: "$token", refresh_token: "$token", expires_in: 10_000_000}}
       end
     ]}
  end

  # 區域確認另有 TeslaApi.User 的測試；這裡讓它放行，專注在 Api 的流程。
  defp user_mock do
    {TeslaApi.User, [], [verify_region: fn _auth -> :ok end]}
  end

  # 以真實的 %Tesla.Env{} 攔在 Finch adapter：刷新、區域與車輛端點各有回應。
  # `refresh:` 可以是 {status, body}，或接收「第幾次呼叫」的函式。
  defp fleet_adapter(pid, opts \\ []) do
    calls = :counters.new(1, [])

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
             region

           {:get, "/api/1/" <> _} ->
             vehicles
         end

       {:ok, %Tesla.Env{env | status: status, headers: [], body: body}}
     end}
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

    test "不是 Fleet 權杖時在送出任何請求前就拒絕，也不動到儲存的權杖", %{test: name} do
      cases = [
        {:invalid_jwt, "opaque-token"},
        {:invalid_jwt, "a.b.c"},
        {:missing_scope, FleetJWT.build(%{"scp" => ["openid", "offline_access"]})},
        {:audience_mismatch, FleetJWT.build(%{"aud" => [FleetJWT.eu()], "ou_code" => "EU"})}
      ]

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil)

        for {reason, access} <- cases do
          assert {:error, %Error{reason: ^reason, message: message}} =
                   Api.sign_in(name, %Tokens{access: access, refresh: "$refresh"})

          assert is_binary(message) and message != ""
          refute message =~ access
        end

        assert [] == requests()
        refute_received {AuthMock, _}
        refute_received {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)
      end
    end

    test "缺少 Client ID 時回報 :missing_client_id，不向上游送出任何請求", %{test: name} do
      Application.put_env(:teslamate, Config, Config.load!(fn _ -> nil end))

      with_mocks [fleet_adapter(self())] do
        :ok = start_api(name, tokens: nil)

        assert {:error, %Error{reason: :missing_client_id}} = Api.sign_in(name, @sign_in_tokens)

        assert [] == requests()
        refute_received {AuthMock, _}
        assert false == Api.signed_in?(name)
      end
    end

    @tag :capture_log
    test "區域不符時擋下登入、清掉剛保存的權杖，並說明原因", %{test: name} do
      with_mocks [fleet_adapter(self(), region: {200, region_body("eu")})] do
        :ok = start_api(name, tokens: nil)

        assert {:error, %Error{reason: :region_mismatch, message: message}} =
                 Api.sign_in(name, @sign_in_tokens)

        assert message =~ "TESLA_FLEET_REGION"

        # 刷新端點已把舊的刷新權杖用掉，所以先保存、確認失敗後再刪除。
        assert_receive {AuthMock, {:save, %TeslaApi.Auth{token: @new_access}}}
        assert_receive {AuthMock, :delete_tokens}

        refute_received {VehiclesMock, :restart}
        assert false == Api.signed_in?(name)
        assert {:error, :not_signed_in} = Api.list_vehicles(name)
      end
    end

    for {label, response} <- [
          {"伺服器錯誤", {503, %{}}},
          {"權杖被拒", {401, %{}}},
          {"被限流", {429, %{}}},
          {"回應格式不明", {200, %{"response" => %{}}}}
        ] do
      @tag :capture_log
      test "區域查詢失敗（#{label}）無法確認時不放行", %{test: name} do
        with_mocks [fleet_adapter(self(), region: unquote(Macro.escape(response)))] do
          :ok = start_api(name, tokens: nil)

          assert {:error, %Error{}} = Api.sign_in(name, @sign_in_tokens)

          assert_receive {AuthMock, {:save, _}}
          assert_receive {AuthMock, :delete_tokens}
          refute_received {VehiclesMock, :restart}
          assert false == Api.signed_in?(name)
        end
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

    test "多台車同時收到 401，只會換一次權杖", %{test: name} do
      clock = start_clock()

      with_mocks [fleet_adapter(self(), vehicles: {401, %{}})] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(31))

        results =
          1..4
          |> Task.async_stream(fn id -> Api.get_vehicle(name, id) end)
          |> Enum.map(fn {:ok, result} -> result end)

        assert results == List.duplicate({:error, :unauthorized}, 4)

        assert [%Tesla.Env{url: @token_url}] = name |> settle() |> refresh_requests()
        assert true == Api.signed_in?(name)
      end
    end

    @tag :capture_log
    test "失敗的刷新同樣算一次嘗試：不連續重打，5 分鐘後重試，仍保持登入", %{test: name} do
      clock = start_clock()

      refresh = fn
        1 ->
          {200,
           %{
             "access_token" => @new_access,
             "refresh_token" => "$new_refresh",
             "expires_in" => 28_800
           }}

        _ ->
          {500, %{"error" => "server_error"}}
      end

      with_mocks [fleet_adapter(self(), refresh: refresh)] do
        :ok = start_api(name, tokens: nil, now: clock.now)
        assert :ok = Api.sign_in(name, @sign_in_tokens)
        assert [_refresh, _region] = requests()

        advance(clock, :timer.seconds(31))
        for _ <- 1..5, do: send(name, :refresh_auth)

        assert [%Tesla.Env{url: @token_url}] = settle(name)

        # 冷卻內的後續事件不再打上游。
        for _ <- 1..5, do: send(name, :refresh_auth)
        assert [] == settle(name)

        assert true == Api.signed_in?(name)

        retry_in = name |> :sys.get_state() |> Map.fetch!(:refresh_timer) |> Process.read_timer()
        assert retry_in in (:timer.minutes(5) - 5_000)..:timer.minutes(5)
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
           get_with_state: fn _, _ ->
             {:error, %TeslaApi.Error{reason: :unauthorized, env: %Tesla.Env{}}}
           end
         ]}

      auth_mock =
        {TeslaApi.Auth, [:passthrough],
         [
           refresh: fn
             %TeslaApi.Auth{token: @access} ->
               auth = %TeslaApi.Auth{
                 token: "$token",
                 refresh_token: "$token",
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
                     # Each 401 may refresh again once the cooldown has passed.
                     advance(clock, :timer.seconds(31))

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
           get_with_state: fn _, _ ->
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
           get_with_state: fn _auth, _id -> {:error, api_error} end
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

      # An error that carries the response must not take the generic path.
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
           get_with_state: fn _auth, _id -> {:error, api_error} end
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
           get_with_state: fn _auth, _id -> {:error, api_error} end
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
           get_with_state: fn _auth, _id -> {:error, api_error} end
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
