defmodule TeslaApi.Auth do
  @moduledoc """
  Fleet API 的權杖狀態與純函式的 JWT 檢查。

  權杖的真偽由 Tesla 判定：刷新端點（`TeslaApi.Auth.Refresh`）與
  `GET /api/1/users/region`（`TeslaApi.User.region/1`）才是確認來源。
  這裡的 JWT 解碼只是把 Base64URL 的標頭與 payload 取出來讀，**不驗證簽章**，
  結果只能用來提早拒絕明顯貼錯的權杖，以及判讀區域與權限；
  不得據此切換任何端點，也不得當成「權杖可信」的證據。
  """

  alias TeslaApi.{Config, Error}

  @vehicle_scope "vehicle_device_data"

  # 每個區域的 Fleet API 對應的 `aud`。這是 Tesla 簽發權杖時固定的值，
  # 與可被 `TESLA_API_HOST` 改寫的連線位址無關。
  @audiences %{
    "na" => "https://fleet-api.prd.na.vn.cloud.tesla.com",
    "eu" => "https://fleet-api.prd.eu.vn.cloud.tesla.com",
    "cn" => "https://fleet-api.prd.cn.vn.cloud.tesla.cn"
  }

  # 權杖本身就是憑證：任何 `inspect/1` 都不該把它印出來。
  @derive {Inspect, except: [:token, :refresh_token]}
  defstruct [:token, :type, :expires_in, :refresh_token, :created_at, :region] ++
              [scopes: [], audience: []]

  @type t :: %__MODULE__{}

  def client do
    Tesla.client(
      [
        {Tesla.Middleware.BaseUrl, Config.auth_host()},
        {Tesla.Middleware.Headers,
         [
           {"user-agent", "TeslaMate/#{TeslaMate.Version.version()}"},
           {"accept", "application/json"}
         ]},
        Tesla.Middleware.FormUrlencoded,
        Tesla.Middleware.DecodeJson,
        # No request and response details, not even on the debug level: the
        # request carries the refresh token, the response the new tokens.
        {Tesla.Middleware.Logger,
         debug: false, format: &TeslaApi.format_log/3, level: &log_level/1}
      ],
      {Tesla.Adapter.Finch, name: TeslaMate.HTTP, receive_timeout: 60_000}
    )
  end

  def post(url, body) do
    Tesla.post(client(), url, body)
  end

  defdelegate refresh(auth), to: __MODULE__.Refresh

  @doc """
  讀出 JWT 的 payload，**不驗證簽章**。

  要求三段、標頭與 payload 都是 Base64URL 編碼的 JSON 物件；
  其他情況一律是 `{:error, :invalid_jwt}`，不洩漏輸入內容。
  """
  @spec decode_claims(term) :: {:ok, map} | {:error, :invalid_jwt}
  def decode_claims(token) when is_binary(token) do
    with [header, payload, signature] when signature != "" <- String.split(token, "."),
         {:ok, %{}} <- decode_segment(header),
         {:ok, %{} = claims} <- decode_segment(payload) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_jwt}
    end
  end

  def decode_claims(_token), do: {:error, :invalid_jwt}

  @doc """
  依權杖內容填入 `scopes`、`audience` 與 `region`。

  解不開的權杖（例如測試用的假字串）得到空的推導欄位，不會失敗；
  是否可接受由 `validate_fleet_token/2` 決定。
  """
  @spec with_claims(t) :: t
  def with_claims(%__MODULE__{token: token} = auth) do
    case decode_claims(token) do
      {:ok, claims} ->
        audience = audience(claims)

        %__MODULE__{
          auth
          | scopes: scopes(claims),
            audience: audience,
            region: region(claims, audience)
        }

      {:error, :invalid_jwt} ->
        %__MODULE__{auth | scopes: [], audience: [], region: nil}
    end
  end

  @doc "權杖的 `scp` 是否包含 `scope`（完全相符）。"
  @spec has_scope?(t, String.t()) :: boolean
  def has_scope?(%__MODULE__{} = auth, scope) when is_binary(scope) do
    scope in with_claims(auth).scopes
  end

  @doc """
  檢查貼入的權杖是 Fleet 權杖：合法的 JWT、含 `vehicle_device_data`，
  且 `aud` 列有 `region`（預設為設定的區域）的 Fleet API。

  成功時回傳填好推導欄位的 `t:t/0`。錯誤的 `reason` 為 `:invalid_jwt`、
  `:missing_scope` 或 `:audience_mismatch`，訊息不含權杖內容。
  只檢查內容，不代表權杖有效；見模組說明。
  """
  @spec validate_fleet_token(t, String.t()) :: {:ok, t} | {:error, %Error{}}
  def validate_fleet_token(%__MODULE__{} = auth, region \\ Config.region()) do
    with {:ok, _claims} <- decode_claims(auth.token),
         %__MODULE__{} = auth <- with_claims(auth),
         :ok <- check_scope(auth),
         :ok <- check_audience(auth, region) do
      {:ok, auth}
    else
      {:error, :invalid_jwt} -> invalid(:invalid_jwt, "權杖不是有效的 Fleet JWT")
      {:error, %Error{}} = error -> error
    end
  end

  @doc """
  串流端點所屬的區域，供串流在 #12 改寫前沿用既有的 `:chinese` / `:global` 分流。

  以權杖推導的區域為準，沒有時採用設定的區域；不再從權杖前綴或簽發者推導。
  """
  @spec region(t) :: :chinese | :global
  def region(%__MODULE__{region: "cn"}), do: :chinese
  def region(%__MODULE__{region: region}) when region in ["na", "eu"], do: :global
  def region(%__MODULE__{}), do: if(Config.region() == "cn", do: :chinese, else: :global)

  defp check_scope(%__MODULE__{scopes: scopes}) do
    if @vehicle_scope in scopes do
      :ok
    else
      invalid(:missing_scope, "權杖缺少 #{@vehicle_scope} 權限")
    end
  end

  defp check_audience(%__MODULE__{audience: audience}, region) do
    expected = Map.get(@audiences, region)

    if expected && expected in Enum.map(audience, &normalize_audience/1) do
      :ok
    else
      invalid(:audience_mismatch, "權杖的 aud 不包含設定區域（#{region}）的 Fleet API")
    end
  end

  defp invalid(reason, message), do: {:error, %Error{reason: reason, message: message}}

  defp decode_segment(segment) do
    with {:ok, json} <- Base.url_decode64(segment, padding: false),
         {:ok, decoded} <- Jason.decode(json) do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp scopes(%{"scp" => scp}) when is_list(scp), do: Enum.filter(scp, &is_binary/1)
  defp scopes(%{"scp" => scp}) when is_binary(scp), do: String.split(scp, " ", trim: true)
  defp scopes(_claims), do: []

  defp audience(%{"aud" => aud}) when is_list(aud), do: Enum.filter(aud, &is_binary/1)
  defp audience(%{"aud" => aud}) when is_binary(aud), do: [aud]
  defp audience(_claims), do: []

  defp region(claims, audience) do
    with ou_code when is_binary(ou_code) <- claims["ou_code"],
         region = String.downcase(ou_code),
         true <- Map.has_key?(@audiences, region) do
      region
    else
      _ -> region_from_audience(audience)
    end
  end

  defp region_from_audience(audience) do
    audience = Enum.map(audience, &normalize_audience/1)

    case for({region, host} <- @audiences, host in audience, do: region) do
      [region] -> region
      _ambiguous_or_none -> nil
    end
  end

  defp normalize_audience(aud), do: aud |> String.trim_trailing("/") |> String.downcase()

  defp log_level({:ok, %Tesla.Env{} = env}) when env.status >= 300, do: :error
  defp log_level({:ok, %Tesla.Env{}}), do: :info
  defp log_level({:error, _reason}), do: :error
end
