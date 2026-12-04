defmodule TeslaApi.Auth.Refresh do
  import TeslaApi.Auth, only: [post: 2]

  alias TeslaApi.{Auth, Config, Error}

  # 這兩種錯誤表示既有的刷新權杖已無法使用（RFC 6749 §5.2 與 Tesla 的定義）。
  @invalid_token_errors ~w(invalid_grant login_required)
  @oauth_errors ~w(invalid_client invalid_request unauthorized_client unsupported_grant_type invalid_scope server_error temporarily_unavailable)

  def refresh(%Auth{} = auth) do
    case Config.client_id() do
      nil ->
        error(:missing_client_id, "請設定 TESLA_FLEET_CLIENT_ID。", nil)

      client_id ->
        data = %{
          grant_type: "refresh_token",
          scope: "openid email offline_access",
          client_id: client_id,
          refresh_token: auth.refresh_token
        }

        (Config.auth_path() <> "/token")
        |> post(data)
        |> handle_response(auth)
    end
  end

  defp handle_response(
         {:ok,
          %Tesla.Env{
            status: 200,
            body: %{"access_token" => token, "expires_in" => expires_in} = body
          }},
         auth
       )
       when is_binary(token) and is_integer(expires_in) do
    {:ok,
     %Auth{
       token: token,
       type: body["token_type"],
       expires_in: expires_in,
       # RFC 6749 §6: without a new refresh token the current one stays valid.
       refresh_token: body["refresh_token"] || auth.refresh_token,
       created_at: body["created_at"]
     }}
  end

  defp handle_response({:ok, %Tesla.Env{body: %{"error" => code}} = env}, _auth)
       when code in @invalid_token_errors,
       do: error(:invalid_tokens, code, env)

  defp handle_response({:ok, %Tesla.Env{status: status} = env}, _auth) when status in 300..399,
    do: redirect_error(env)

  defp handle_response({:ok, %Tesla.Env{body: %{"error" => code}} = env}, _auth)
       when code in @oauth_errors,
       do: error(:token_refresh, code, env)

  defp handle_response({:ok, %Tesla.Env{status: 200} = env}, _auth),
    do: error(:token_refresh, "invalid token response", env)

  defp handle_response({:ok, %Tesla.Env{status: status} = env}, _auth),
    do: error(:token_refresh, "HTTP #{status}", env)

  defp handle_response({:error, {Tesla.Middleware.JSON, :decode, _reason}}, _auth),
    do: error(:token_refresh, "invalid token response", nil)

  defp handle_response({:error, reason}, _auth),
    do: error(:token_refresh, transport_message(reason), nil)

  defp error(reason, message, env) do
    {:error, Error.redacted(%Error{reason: reason, message: message, env: env})}
  end

  # The target goes without userinfo, query and fragment, which can carry
  # credentials, into the message and, as the error gets logged, into its
  # location header.
  defp redirect_error(%Tesla.Env{} = env) do
    case Tesla.get_header(env, "location") do
      nil ->
        error(:token_refresh, "HTTP #{env.status}", env)

      location ->
        %URI{} = uri = URI.merge(env.url, location)
        target = URI.to_string(%URI{uri | userinfo: nil, query: nil, fragment: nil})

        env =
          env
          |> Tesla.delete_header("location")
          |> Tesla.put_header("location", target)

        error(:token_refresh, "redirected to #{target}", env)
    end
  end

  defp transport_message(%Mint.TransportError{reason: reason}), do: transport_message(reason)
  defp transport_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp transport_message(_reason), do: "transport error"
end
