defmodule TeslaApi.UserTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Mock

  alias TeslaApi.{Auth, Config, Error, User}

  @auth %Auth{token: "user-access-token", refresh_token: "user-refresh-token"}
  @region_body %{
    "response" => %{
      "region" => "na",
      "fleet_api_base_url" => "https://fleet-api.prd.na.vn.cloud.tesla.com"
    }
  }

  setup do
    config = Application.fetch_env!(:teslamate, Config)
    Application.put_env(:teslamate, Config, Config.load!(fn _ -> nil end))
    on_exit(fn -> Application.put_env(:teslamate, Config, config) end)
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

  defp region(response, auth \\ @auth) do
    with_mocks [adapter_mock(self(), response)] do
      with_log(fn -> User.region(auth) end)
    end
  end

  describe "region/1" do
    test "以使用者權杖呼叫官方的 /api/1/users/region，不帶任何參數" do
      assert {{:ok, _}, _log} = region(status: 200, body: @region_body)

      assert_received {:request, %Tesla.Env{} = env}
      assert env.method == :get
      assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/users/region"
      assert Tesla.get_header(env, "Authorization") == "Bearer user-access-token"
      assert env.query == []
      assert env.body == nil
    end

    test "回傳區域與該區域的 Fleet API 位址" do
      assert {{:ok, result}, _log} = region(status: 200, body: @region_body)

      assert result == %{
               region: "na",
               fleet_api_base_url: "https://fleet-api.prd.na.vn.cloud.tesla.com"
             }
    end

    test "回應不完整是無效回應" do
      for body <- [
            %{},
            %{"response" => %{}},
            %{"response" => %{"region" => "na"}},
            %{"response" => %{"fleet_api_base_url" => "https://x.example"}},
            %{"response" => %{"region" => 1, "fleet_api_base_url" => "https://x.example"}},
            %{"response" => "na"},
            "<html></html>"
          ] do
        assert {{:error, %Error{reason: :region_lookup, message: "invalid region response"}}, _} =
                 region(status: 200, body: body)
      end
    end

    test "401 是 :unauthorized" do
      assert {{:error, %Error{reason: :unauthorized}}, _log} = region(status: 401, body: %{})
    end

    test "412 是 :partner_not_registered，不外露上游本文" do
      assert {{:error,
               %Error{reason: :partner_not_registered, message: "partner_not_registered"} = error},
              _log} = region(status: 412, body: %{"error" => "secret-partner-body"})

      refute inspect(error) =~ "secret-partner-body"
    end

    test "421 是 :incorrect_region，不外露上游本文" do
      assert {{:error, %Error{reason: :incorrect_region, message: "incorrect_region"} = error},
              _log} = region(status: 421, body: %{"error" => "secret-region-body"})

      refute inspect(error) =~ "secret-region-body"
    end

    test "429 是 :too_many_requests，並帶 retry-after 秒數" do
      assert {{:error, %Error{reason: :too_many_requests, message: 42}}, _log} =
               region(status: 429, headers: [{"retry-after", "42"}], body: "")
    end

    test "429 沒有或無法解析 retry-after 時預設 300 秒" do
      for headers <- [[], [{"retry-after", "Wed, 21 Oct 2026 07:28:00 GMT"}]] do
        assert {{:error, %Error{reason: :too_many_requests, message: 300}}, _log} =
                 region(status: 429, headers: headers, body: "")
      end
    end

    test "其他狀態碼指出狀態，不帶上游內容" do
      assert {{:error, %Error{reason: :region_lookup, message: "HTTP 503"} = error}, _log} =
               region(status: 503, body: %{"error" => "secret-upstream-text"})

      refute inspect(error) =~ "secret-upstream-text"
    end

    test "不跟隨重導，且 Location 被遮蔽" do
      location = "https://user:marker@example.com/arbitrary-marker?token=marker#marker"

      assert {{:error, %Error{reason: :region_lookup, message: "HTTP 302"} = error}, log} =
               region(status: 302, headers: [{"location", location}], body: "")

      assert_received {:request, _}
      refute_received {:request, _}

      assert Tesla.get_headers(error.env, "location") == ["[redacted]"]
      refute inspect(error) =~ "marker"
      refute log =~ "marker"
    end

    test "傳輸錯誤的內容不進入錯誤或日誌" do
      secret = "transport-marker"

      assert {{:error, %Error{reason: :region_lookup} = error}, log} =
               region({:error, {:transport, secret}})

      refute inspect(error) =~ secret
      refute log =~ secret
    end

    test "偵錯層級的日誌與錯誤都不含權杖或上游回應" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      body = %{"error" => "echo user-access-token user-refresh-token"}

      assert {{:error, %Error{} = error}, log} = region(status: 401, body: body)

      assert log =~ "-> 401"

      for secret <- ["user-access-token", "user-refresh-token"] do
        refute log =~ secret
        refute inspect(error) =~ secret
      end
    end

    test "上游即使回傳 fleet_api_base_url，也不改變後續請求的端點" do
      body = %{
        "response" => %{"region" => "eu", "fleet_api_base_url" => "https://attacker.example"}
      }

      assert {{:ok, %{region: "eu"}}, _log} = region(status: 200, body: body)
      assert Config.api_host() == "https://fleet-api.prd.na.vn.cloud.tesla.com"
    end
  end

  describe "verify_region/2" do
    defp verify_region(response, expected \\ nil) do
      with_mocks [adapter_mock(self(), response)] do
        with_log(fn ->
          if expected, do: User.verify_region(@auth, expected), else: User.verify_region(@auth)
        end)
      end
    end

    defp region_body(region) do
      %{
        "response" => %{
          "region" => region,
          "fleet_api_base_url" => "https://fleet-api.prd.#{region}.vn.cloud.tesla.com"
        }
      }
    end

    test "帳號區域與設定的區域相符時通過" do
      assert {:ok, _log} = verify_region(status: 200, body: region_body("na"))
    end

    test "可指定要比對的區域，大小寫與前後空白不拘" do
      assert {:ok, _log} = verify_region([status: 200, body: region_body("EU")], "eu")
      assert {:ok, _log} = verify_region([status: 200, body: region_body(" NA ")], "na")
      assert {:ok, _log} = verify_region([status: 200, body: region_body("Cn")], " CN ")
    end

    test "設定的區域大小寫不同時也相容" do
      assert {:ok, _log} = verify_region([status: 200, body: region_body("na")], "NA")
    end

    test "區域不符時以 :incorrect_region 擋下，訊息是穩定的代碼" do
      assert {{:error, %Error{reason: :incorrect_region, message: "region_mismatch"}}, _log} =
               verify_region(status: 200, body: region_body("eu"))
    end

    test "上游回傳未知的區域時，同樣擋下，且錯誤不帶出上游內容" do
      assert {{:error, %Error{reason: :incorrect_region} = error}, _log} =
               verify_region(status: 200, body: region_body("secret-upstream-region"))

      refute inspect(error) =~ "secret-upstream-region"
      assert Exception.message(error) == "region_mismatch"
    end

    test "查詢本身失敗時原樣回傳該錯誤，不當成通過" do
      assert {{:error, %Error{reason: :region_lookup, message: "HTTP 503"}}, _log} =
               verify_region(status: 503, body: "")

      assert {{:error, %Error{reason: :unauthorized}}, _log} =
               verify_region(status: 401, body: %{})

      assert {{:error, %Error{reason: :too_many_requests}}, _log} =
               verify_region(status: 429, body: "")

      assert {{:error, %Error{reason: :partner_not_registered}}, _log} =
               verify_region(status: 412, body: %{"error" => "account must be registered"})

      assert {{:error, %Error{reason: :incorrect_region}}, _log} =
               verify_region(status: 421, body: %{"error" => "wrong region"})
    end
  end
end
