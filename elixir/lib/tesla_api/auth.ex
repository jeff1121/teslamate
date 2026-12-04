defmodule TeslaApi.Auth do
  alias TeslaApi.{Config, Error}

  @default_headers [
    {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8"},
    {"Accept-Language", "en-US,de-DE;q=0.5"}
  ]

  def client do
    Tesla.client(
      [
        {Tesla.Middleware.BaseUrl, Config.auth_host()},
        {Tesla.Middleware.Headers,
         [{"user-agent", "TeslaMate/#{TeslaMate.Version.version()}"} | @default_headers]},
        Tesla.Middleware.JSON,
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

  defstruct [:token, :type, :expires_in, :refresh_token, :created_at]

  defdelegate refresh(auth), to: __MODULE__.Refresh

  def issuer_url(%__MODULE__{token: access_token}) do
    case derive_issuer_url_from_oat(access_token) do
      {:ok, issuer_url} ->
        issuer_url

      :error ->
        case decode_jwt_payload(access_token) do
          {:ok, %{"iss" => issuer_url}} -> issuer_url
          _ -> configured_issuer_url()
        end
    end
  end

  def region(%__MODULE__{} = auth) do
    tld =
      auth
      |> issuer_url()
      |> URI.parse()
      |> Map.fetch!(:host)
      |> String.split(".")
      |> List.last()

    case tld do
      "cn" -> :chinese
      "com" -> :global
      _other -> :other
    end
  end

  defp derive_issuer_url_from_oat("qts-" <> _), do: {:ok, configured_issuer_url()}
  defp derive_issuer_url_from_oat("eu-" <> _), do: {:ok, configured_issuer_url()}
  defp derive_issuer_url_from_oat("cn-" <> _), do: {:ok, configured_issuer_url()}
  defp derive_issuer_url_from_oat(_), do: :error

  defp configured_issuer_url, do: Config.auth_host() <> Config.auth_path()

  defp decode_jwt_payload(jwt) do
    with [_algo, payload, _signature] <- String.split(jwt, "."),
         {:ok, payload} <- Base.decode64(payload, padding: false),
         {:ok, payload} <- Jason.decode(payload) do
      {:ok, payload}
    else
      l when is_list(l) ->
        Error.into({:error, :invalid_jwt}, :invalid_access_token)

      {:error, reason} ->
        Error.into({:error, reason}, :invalid_access_token)

      _error ->
        Error.into({:error, "Invalid access token"}, :invalid_access_token)
    end
  end

  defp log_level({:ok, %Tesla.Env{} = env}) when env.status >= 300, do: :error
  defp log_level({:ok, %Tesla.Env{}}), do: :info
  defp log_level({:error, _reason}), do: :error
end
