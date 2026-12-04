defmodule TeslaMate.HTTP do
  require Logger

  alias TeslaApi.Config

  def pools do
    nominatim_proxy =
      case build_proxy_opts_from_env("NOMINATIM_PROXY") do
        {:ok, opts} -> opts
        {:none, _} -> []
        {:error, _} -> []
      end

    auth_pool = [
      protocols: [:http1, :http2],
      conn_opts: [transport_opts: [versions: [:"tlsv1.3"]]]
    ]

    %{
      "https://nominatim.openstreetmap.org" => [size: 3] ++ nominatim_proxy,
      "https://api.github.com" => [size: 1],
      Config.api_host() => [size: Config.api_pool_size()],
      :default => [size: System.get_env("HTTP_POOL_SIZE", "5") |> String.to_integer()]
    }
    |> Map.update(Config.auth_host(), auth_pool, &Keyword.merge(&1, auth_pool))
  end

  @pool_timeout System.get_env("HTTP_POOL_TIMEOUT", "10000") |> String.to_integer()

  @spec build_proxy_opts_from_env(binary) :: {:ok, keyword} | {:none, []} | {:error, []}
  defp build_proxy_opts_from_env(var) do
    url = System.get_env(var)

    case url do
      nil ->
        Logger.info("[proxy] #{var} unset -> fallback: no proxy")
        {:none, []}

      _ ->
        uri = URI.parse(url)

        cond do
          uri.scheme != "http" ->
            Logger.warning("[proxy] #{var} unsupported scheme (only http). fallback: no proxy")

            {:error, []}

          is_nil(uri.host) or uri.host == "" ->
            Logger.warning("[proxy] #{var} invalid URI: missing host. fallback: no proxy")

            {:error, []}

          not is_integer(uri.port) ->
            Logger.warning("[proxy] #{var} invalid URI: missing/invalid port. fallback: no proxy")

            {:error, []}

          true ->
            opts = [conn_opts: [proxy: {:http, uri.host, uri.port, []}]]
            Logger.info("[proxy] set http proxy host=#{uri.host} port=#{uri.port}")
            {:ok, opts}
        end
    end
  end

  def child_spec(_arg) do
    Finch.child_spec(name: __MODULE__, pools: pools())
  end

  def get(url, opts \\ []) do
    {headers, opts} =
      opts
      |> Keyword.put_new(:pool_timeout, @pool_timeout)
      |> Keyword.pop(:headers, [])

    Finch.build(:get, url, headers, nil)
    |> Finch.request(__MODULE__, opts)
  end

  def post(url, body \\ nil, opts \\ []) do
    {headers, opts} =
      opts
      |> Keyword.put_new(:pool_timeout, @pool_timeout)
      |> Keyword.pop(:headers, [])

    Finch.build(:post, url, headers, body)
    |> Finch.request(__MODULE__, opts)
  end
end
