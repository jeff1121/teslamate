defmodule TeslaApiTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mock

  alias TeslaApi.{Auth, Error, Vehicle}

  test "redacts token query params from request logs" do
    secret = "secret-query-token"

    log =
      %Tesla.Env{
        method: :get,
        url: "https://owner-api.teslamotors.com/api/1/vehicles/1/vehicle_data?token=#{secret}"
      }
      |> TeslaApi.format_log({:ok, %Tesla.Env{status: 408}}, 18_345)
      |> IO.iodata_to_binary()

    refute log =~ secret
    assert log =~ "redacted"
    assert log =~ "GET https://owner-api.teslamotors.com"
    assert log =~ "-> 408"
  end

  test "redacts the userinfo from request logs" do
    log =
      %Tesla.Env{method: :post, url: "https://user:secret@auth.example/token"}
      |> TeslaApi.format_log({:ok, %Tesla.Env{status: 200}}, 18_345)
      |> IO.iodata_to_binary()

    refute log =~ "secret"
    assert log =~ "POST https://[redacted]@auth.example/token -> 200"
  end

  test "車輛請求失敗時不在偵錯日誌或錯誤內容保留權杖" do
    secret = "vehicle-access-marker"
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      with_mock Tesla.Adapter.Finch,
        call: fn env, _opts ->
          body = %{"error" => "echoed-#{secret}"}
          {:ok, %{env | status: 401, body: body}}
        end do
        capture_log(fn ->
          assert {:error, %Error{reason: :unauthorized, env: env}} =
                   Vehicle.list(%Auth{token: secret})

          refute inspect(env) =~ secret
        end)
      end

    assert log =~ "-> 401"
    refute log =~ secret
  end

  test "傳輸錯誤的任意內容不進入日誌或車輛錯誤" do
    secret = "transport-error-marker"

    log =
      with_mock Tesla.Adapter.Finch, call: fn _env, _opts -> {:error, {:transport, secret}} end do
        capture_log(fn ->
          assert {:error, %Error{reason: :unknown} = error} =
                   Vehicle.list(%Auth{token: "test-bearer"})

          refute inspect(error) =~ secret
        end)
      end

    assert log =~ "-> error"
    refute log =~ secret
  end
end
