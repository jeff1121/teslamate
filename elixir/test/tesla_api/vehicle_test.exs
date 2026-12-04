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
  defp adapter_mock(pid, response_body) do
    {Tesla.Adapter.Finch, [],
     call: fn %Tesla.Env{} = env, _opts ->
       send(pid, {:request, env})
       {:ok, %Tesla.Env{env | status: 200, body: response_body}}
     end}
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
      assert env.url == "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/products"
    end
  end

  test "get_with_state/2 sends the bearer token and the endpoints query" do
    with_mocks [adapter_mock(self(), %{"response" => %{"id" => 42, "state" => "online"}})] do
      assert {:ok, %Vehicle{id: 42, state: "online"}} =
               Vehicle.get_with_state(%Auth{token: "secret-access-token"}, 42)

      assert_receive {:request, %Tesla.Env{} = env}
      assert Tesla.get_header(env, "Authorization") == "Bearer secret-access-token"

      assert env.url ==
               "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/42/vehicle_data"

      assert [endpoints: "charge_state;" <> _] = env.query
    end
  end
end
