defmodule TeslaApi.VehicleTest do
  use ExUnit.Case, async: false

  import Mock

  alias TeslaApi.{Auth, Config, Vehicle}

  setup do
    config = Application.fetch_env!(:teslamate, Config)
    Application.put_env(:teslamate, Config, Config.load!(fn _ -> nil end))
    on_exit(fn -> Application.put_env(:teslamate, Config, config) end)
  end

  # 防止 #4780/#5468 復發：請求選項必須將存取權杖傳給 TokenAuth。
  defp adapter_mock(pid, responder) when is_function(responder, 1) do
    {Tesla.Adapter.Finch, [],
     call: fn %Tesla.Env{} = env, _opts ->
       send(pid, {:request, env})
       {:ok, responder.(env)}
     end}
  end

  defp adapter_mock(pid, response_body) do
    adapter_mock(pid, fn %Tesla.Env{} = env ->
      %Tesla.Env{env | status: 200, body: response_body}
    end)
  end

  test "列出車輛時使用官方主機，TOKEN 不會取代使用者權杖" do
    legacy_token = System.get_env("TOKEN")
    System.put_env("TOKEN", "old-proxy-marker")

    on_exit(fn ->
      if legacy_token, do: System.put_env("TOKEN", legacy_token), else: System.delete_env("TOKEN")
    end)

    with_mocks [adapter_mock(self(), %{"response" => []})] do
      assert {:ok, []} = Vehicle.list(%Auth{token: "secret-access-token"})

      assert_receive {:request, %Tesla.Env{} = env}
      assert Tesla.get_header(env, "Authorization") == "Bearer secret-access-token"
      assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles"
    end
  end

  test "列出超過一百台車輛時，以同一 Fleet 路徑取得下一頁" do
    vehicles = Enum.map(1..101, &%{"id" => &1, "vehicle_id" => &1, "vin" => "TESTVIN#{&1}"})
    {first, last} = Enum.split(vehicles, 100)

    responder = fn %Tesla.Env{} = env ->
      body =
        case Keyword.get(env.query, :page, 1) do
          1 -> %{"response" => first, "pagination" => %{"next" => 2}}
          2 -> %{"response" => last, "pagination" => %{"next" => nil}}
        end

      %Tesla.Env{env | status: 200, body: body}
    end

    with_mocks [adapter_mock(self(), responder)] do
      assert {:ok, result} = Vehicle.list(%Auth{token: "test-bearer"})
      assert Enum.map(result, & &1.id) == Enum.to_list(1..101)

      assert_receive {:request, %Tesla.Env{query: [page: 1, per_page: 100]}}
      assert_receive {:request, %Tesla.Env{query: [page: 2, per_page: 100]} = env}
      assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles"
      assert Tesla.get_header(env, "Authorization") == "Bearer test-bearer"
      refute_received {:request, _}
    end
  end

  test "分頁連結僅提供同一官方端點的下一頁頁碼" do
    responder = fn %Tesla.Env{query: query} = env ->
      page = Keyword.get(query, :page, 1)

      next =
        case page do
          1 -> env.url <> "?page=2&per_page=100"
          2 -> "?page=3"
          3 -> nil
        end

      body = %{
        "response" => [%{"id" => page, "vehicle_id" => page, "vin" => "TESTVIN#{page}"}],
        "pagination" => %{"next" => next}
      }

      %Tesla.Env{env | status: 200, body: body}
    end

    with_mocks [adapter_mock(self(), responder)] do
      assert {:ok, result} = Vehicle.list(%Auth{token: "test-bearer"})
      assert Enum.map(result, & &1.id) == [1, 2, 3]

      for page <- 1..3 do
        assert_receive {:request, %Tesla.Env{query: [page: ^page, per_page: 100]} = env}
        assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles"
      end
    end
  end

  for next <- ["https://example.invalid/api/1/vehicles?page=2", "/api/1/other?page=2", 1] do
    @tag next_page: next
    test "不跟隨外部、錯誤端點或未前進的分頁：#{inspect(next)}", %{next_page: next} do
      with_mocks [adapter_mock(self(), %{"response" => [], "pagination" => %{"next" => next}})] do
        assert {:error, %TeslaApi.Error{reason: :invalid_pagination, env: %Tesla.Env{body: nil}}} =
                 Vehicle.list(%Auth{token: "test-bearer"})

        assert_receive {:request, %Tesla.Env{query: [page: 1, per_page: 100]}}
        refute_received {:request, _}
      end
    end
  end

  @vin "5YJ3E1EA7KF000001"
  @base_endpoints "charge_state;climate_state;closures_state;drive_state;vehicle_config;vehicle_state"

  defp auth_with_location do
    %Auth{token: FleetJWT.build(%{"scp" => ["vehicle_device_data", "vehicle_location"]})}
  end

  test "以 VIN 取得單車狀態，並保留共享車輛的隱私限制" do
    body = %{"response" => %{"vin" => @vin, "granular_access" => %{"hide_private" => true}}}

    with_mocks [adapter_mock(self(), body)] do
      assert {:ok, %{vin: @vin, hide_private: true}} =
               Vehicle.get(%Auth{token: "test-bearer"}, @vin)

      assert_receive {:request, %Tesla.Env{} = env}
      assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/#{@vin}"
    end
  end

  test "無定位授權時，僅請求標準端點並丟棄意外收到的座標" do
    token = FleetJWT.build()

    body = %{
      "response" => %{
        "vin" => @vin,
        "drive_state" => %{"latitude" => 25.0, "longitude" => 121.0, "speed" => 14}
      }
    }

    with_mocks [adapter_mock(self(), body)] do
      assert {:ok, %Vehicle{drive_state: %{latitude: nil, longitude: nil, speed: 14}}} =
               Vehicle.get_with_state(%Auth{token: token}, @vin)

      assert_receive {:request, %Tesla.Env{} = env}
      assert Tesla.get_header(env, "Authorization") == "Bearer #{token}"

      assert env.url ==
               "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/#{@vin}/vehicle_data"

      assert env.query == [endpoints: @base_endpoints]
    end
  end

  test "定位權限只套用到允許的車輛" do
    body = %{"response" => %{"drive_state" => %{"latitude" => 25.0, "longitude" => 121.0}}}
    auth = auth_with_location()

    with_mocks [adapter_mock(self(), body)] do
      assert {:ok, %Vehicle{drive_state: %{latitude: 25.0, longitude: 121.0}}} =
               Vehicle.get_with_state(auth, @vin)

      endpoints = @base_endpoints <> ";location_data"
      assert_receive {:request, %Tesla.Env{query: [endpoints: ^endpoints]}}

      assert {:ok, %Vehicle{drive_state: %{latitude: nil, longitude: nil}}} =
               Vehicle.get_with_state(auth, @vin, include_location: false)

      assert_receive {:request, %Tesla.Env{query: [endpoints: @base_endpoints]}}
    end
  end

  for {status, reason} <- [
        {402, :payment_required},
        {403, :forbidden},
        {404, :vehicle_not_found},
        {405, :vehicle_in_service},
        {408, :vehicle_unavailable},
        {412, :partner_not_registered},
        {421, :incorrect_region}
      ] do
    @tag failure: {status, reason}
    test "Fleet HTTP #{status} 的錯誤分類不依賴舊字串", %{failure: {status, reason}} do
      reply = fn %Tesla.Env{} = env ->
        %Tesla.Env{env | status: status, body: %{"error" => "上游內容不應轉傳"}}
      end

      with_mocks [adapter_mock(self(), reply)] do
        assert {:error,
                %TeslaApi.Error{reason: ^reason, env: %Tesla.Env{status: ^status, body: nil}}} =
                 Vehicle.get(%Auth{token: "test-bearer"}, @vin)
      end
    end
  end

  test "只在確實請求定位且上游拒絕定位權限時分類為位置拒絕" do
    reply = fn %Tesla.Env{} = env ->
      %Tesla.Env{
        env
        | status: 403,
          body: %{
            "error" => "forbidden",
            "error_description" => "Missing scope: vehicle_location"
          }
      }
    end

    with_mocks [adapter_mock(self(), reply)] do
      auth = auth_with_location()

      assert {:error, %TeslaApi.Error{reason: :location_access_denied}} =
               Vehicle.get_with_state(auth, @vin)

      assert {:error, %TeslaApi.Error{reason: :forbidden}} =
               Vehicle.get_with_state(auth, @vin, include_location: false)
    end
  end

  test "429 的 Retry-After 可使用 HTTP 日期" do
    retry_at = DateTime.add(DateTime.utc_now(), 600, :second)
    header = Calendar.strftime(retry_at, "%a, %d %b %Y %H:%M:%S GMT")

    reply = fn %Tesla.Env{} = env ->
      %Tesla.Env{env | status: 429, headers: [{"retry-after", header}]}
    end

    with_mocks [adapter_mock(self(), reply)] do
      assert {:error, %TeslaApi.Error{reason: :too_many_requests, message: seconds}} =
               Vehicle.get(%Auth{token: "test-bearer"}, @vin)

      assert seconds in 598..600
    end
  end

  for {headers, delay} <- [
        {[], 300},
        {[{"retry-after", "not a delay"}, {"ratelimit-reset", "-10"}], 300},
        {[{"Retry-After", "30"}, {"RateLimit-Reset", "60"}, {"RateLimit-Data-Reset", "90"}], 90}
      ] do
    @tag limits: {headers, delay}
    test "429 使用可辨識的最長退避，缺失或無效時使用預設：#{inspect(headers)}", %{
      limits: {headers, delay}
    } do
      reply = fn %Tesla.Env{} = env ->
        %Tesla.Env{env | status: 429, headers: headers, body: %{"error" => "上游內容不應轉傳"}}
      end

      with_mocks [adapter_mock(self(), reply)] do
        assert {:error,
                %TeslaApi.Error{
                  reason: :too_many_requests,
                  message: ^delay,
                  env: %Tesla.Env{body: nil}
                }} = Vehicle.get(%Auth{token: "test-bearer"}, @vin)
      end
    end
  end

  test "用量摘要區分限流狀態並以等待秒數呈現重設資訊" do
    start_supervised!(TeslaApi.Usage)
    reset_at = System.system_time(:second) + 130

    reply = fn %Tesla.Env{} = env ->
      %Tesla.Env{
        env
        | status: 429,
          headers: [
            {"RateLimit-Data-Limit", "60"},
            {"RateLimit-Data-Remaining", "10"},
            {"RateLimit-Other-Remaining", "4"},
            {"RateLimit-Data-Reset", Integer.to_string(reset_at)},
            {"RateLimit-Unknown-Remaining", "synthetic-header-marker"}
          ],
          body: %{"error" => "synthetic-response-marker"}
      }
    end

    with_mocks [adapter_mock(self(), reply)] do
      assert {:error, %TeslaApi.Error{reason: :too_many_requests}} =
               Vehicle.get(%Auth{token: "synthetic-token-marker"}, @vin)
    end

    snapshot = TeslaApi.Usage.snapshot()

    assert %{
             counts: %{{:vehicle, :too_many_requests} => 1},
             rate_limits: %{vehicle: %{limit: 60, remaining: 4, reset: wait}}
           } = snapshot

    assert wait in 128..130
    refute inspect(snapshot) =~ "synthetic-"
    refute inspect(snapshot) =~ @vin
  end

  test "RateLimit-Reset 可以是 Unix 時間點" do
    reset_at = System.system_time(:second) + 600

    reply = fn %Tesla.Env{} = env ->
      %Tesla.Env{env | status: 429, headers: [{"ratelimit-reset", Integer.to_string(reset_at)}]}
    end

    with_mocks [adapter_mock(self(), reply)] do
      assert {:error, %TeslaApi.Error{reason: :too_many_requests, message: seconds}} =
               Vehicle.get(%Auth{token: "test-bearer"}, @vin)

      assert seconds in 598..600
    end
  end
end
