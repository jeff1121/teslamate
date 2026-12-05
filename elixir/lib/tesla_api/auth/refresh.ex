defmodule TeslaApi.Auth.Refresh do
  import TeslaApi.Auth, only: [post: 2]

  alias TeslaApi.{Auth, Config, Error, Usage}

  # 這兩種錯誤表示既有的刷新權杖已無法使用（RFC 6749 §5.2 與 Tesla 的定義）。
  @invalid_token_errors ~w(invalid_grant login_required)
  @oauth_errors ~w(invalid_client invalid_request unauthorized_client unsupported_grant_type invalid_scope server_error temporarily_unavailable)

  def refresh(%Auth{} = auth) do
    case Auth.fetch_client_id() do
      {:error, %Error{}} = error ->
        error

      {:ok, client_id} ->
        data = %{
          grant_type: "refresh_token",
          client_id: client_id,
          refresh_token: auth.refresh_token
        }

        (Config.auth_path() <> "/token")
        |> post(data)
        |> Usage.observe(:refresh)
        |> handle_response(auth)
    end
  end

  defp handle_response(
         {:ok,
          %Tesla.Env{
            status: 200,
            body: %{"access_token" => token, "expires_in" => expires_in} = body
          } = env},
         auth
       )
       when is_binary(token) and token != "" and is_integer(expires_in) and expires_in > 0 do
    if String.trim(token) == "" do
      error(:token_refresh, "invalid token response", env)
    else
      {:ok,
       Auth.with_claims(%Auth{
         token: token,
         type: body["token_type"],
         expires_in: expires_in,
         # RFC 6749 §6: without a new refresh token the current one stays valid.
         refresh_token: non_blank(body["refresh_token"]) || auth.refresh_token,
         created_at: body["created_at"]
       })}
    end
  end

  # 不跟隨重導，也不將上游提供的目的網址帶入錯誤訊息。
  defp handle_response({:ok, %Tesla.Env{status: status} = env}, _auth) when status in 300..399,
    do: error(:token_refresh, "HTTP #{status}", env)

  defp handle_response({:ok, %Tesla.Env{body: %{"error" => code}} = env}, _auth)
       when code in @invalid_token_errors,
       do: error(:invalid_tokens, code, env)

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

  defp non_blank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp non_blank(_value), do: nil

  defp transport_message(%Mint.TransportError{reason: reason}), do: transport_message(reason)
  defp transport_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp transport_message(_reason), do: "transport error"
end
