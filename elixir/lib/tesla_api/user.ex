defmodule TeslaApi.User do
  @moduledoc """
  Fleet API 的使用者端點。
  """

  alias TeslaApi.{Auth, Config, Error}

  @default_retry_after 300
  @known_regions ~w(na eu cn)

  @type region :: %{region: String.t(), fleet_api_base_url: String.t()}

  @doc """
  查詢帳號所在的區域（`GET /api/1/users/region`）。

  以使用者權杖呼叫，不帶任何參數。回傳的 `fleet_api_base_url` 只供比對，
  呼叫端不得據此切換端點；實際使用的主機一律來自 `TeslaApi.Config`。
  """
  @spec region(Auth.t()) :: {:ok, region} | {:error, %Error{}}
  def region(%Auth{} = auth) do
    "/api/1/users/region"
    |> TeslaApi.get(opts: [access_token: auth.token])
    |> handle_response()
  end

  @doc """
  確認帳號所在的區域與設定的區域（預設 `TESLA_FLEET_REGION`）一致。

  區域不符時回傳 `:region_mismatch`，訊息說明兩邊的區域；上游回傳的區域只有在
  是已知的 `na`／`eu`／`cn` 時才會寫進訊息。查詢本身失敗時原樣回傳該錯誤，
  不視為通過：無法確認就不放行。
  """
  @spec verify_region(Auth.t(), String.t()) :: :ok | {:error, %Error{}}
  def verify_region(%Auth{} = auth, expected \\ Config.region()) do
    with {:ok, %{region: region}} <- region(auth) do
      if String.downcase(region) == expected do
        :ok
      else
        {:error, %Error{reason: :region_mismatch, message: mismatch_message(region, expected)}}
      end
    end
  end

  defp mismatch_message(region, expected) do
    actual = String.downcase(region)
    actual = if actual in @known_regions, do: actual, else: "未知區域"

    "帳號所屬區域（#{actual}）與設定的 TESLA_FLEET_REGION（#{expected}）不符，" <>
      "請調整 TESLA_FLEET_REGION 後，以對應區域的權杖重新登入。"
  end

  defp handle_response(
         {:ok,
          %Tesla.Env{
            status: 200,
            body: %{"response" => %{"region" => region, "fleet_api_base_url" => url}}
          }}
       )
       when is_binary(region) and is_binary(url) do
    {:ok, %{region: region, fleet_api_base_url: url}}
  end

  defp handle_response({:ok, %Tesla.Env{status: 200} = env}),
    do: error(:region_lookup, "invalid region response", env)

  defp handle_response({:ok, %Tesla.Env{status: 401} = env}),
    do: error(:unauthorized, nil, env)

  defp handle_response({:ok, %Tesla.Env{status: 429} = env}),
    do: error(:too_many_requests, retry_after(env), env)

  # 不跟隨重導，也不將上游提供的內容帶入錯誤訊息。
  defp handle_response({:ok, %Tesla.Env{status: status} = env}),
    do: error(:region_lookup, "HTTP #{status}", env)

  # 傳輸層的原因可能夾帶任意內容，不帶入錯誤。
  defp handle_response({:error, _reason}),
    do: {:error, %Error{reason: :region_lookup, message: "transport error"}}

  defp retry_after(%Tesla.Env{} = env) do
    with value when is_binary(value) <- Tesla.get_header(env, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(value) do
      seconds
    else
      _ -> @default_retry_after
    end
  end

  defp error(reason, message, env) do
    {:error, Error.redacted(%Error{reason: reason, message: message, env: env})}
  end
end
