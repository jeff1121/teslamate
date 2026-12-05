defmodule TeslaApi.Vehicle do
  alias __MODULE__.State.{Charge, Climate, Drive, VehicleConfig, VehicleState}
  alias TeslaApi.{Auth, Error, Usage}

  @type t :: %__MODULE__{}

  defstruct id: nil,
            vehicle_id: nil,
            vin: nil,
            tokens: [],
            state: "unknown",
            option_codes: [],
            in_service: false,
            hide_private: false,
            display_name: nil,
            color: nil,
            calendar_enabled: nil,
            backseat_token: nil,
            backseat_token_updated_at: nil,
            api_version: nil,
            charge_state: nil,
            climate_state: nil,
            drive_state: nil,
            gui_settings: nil,
            vehicle_config: nil,
            vehicle_state: nil

  @vehicles_path "/api/1/vehicles"
  @data_endpoints "charge_state;climate_state;closures_state;drive_state;vehicle_config;vehicle_state"
  @page_size 100
  # 避免異常的分頁回應持續引發付費請求。
  @max_page 100

  def list(%Auth{} = auth), do: list_page(auth, 1, [])

  defp list_page(auth, page, acc) do
    response =
      TeslaApi.get(@vehicles_path,
        query: [page: page, per_page: @page_size],
        opts: [access_token: auth.token]
      )
      |> Usage.observe(:vehicles)

    case response do
      {:ok, %Tesla.Env{status: status, body: %{"response" => vehicles} = body} = env}
      when status in 200..299 and is_list(vehicles) ->
        allow_location? = Auth.has_scope?(auth, "vehicle_location")
        page_vehicles = Enum.map(list_result(vehicles), &restrict_location(&1, allow_location?))
        acc = [page_vehicles | acc]

        case next_page(body["pagination"], page, env.url) do
          :done -> {:ok, acc |> Enum.reverse() |> List.flatten()}
          {:next, next} -> list_page(auth, next, acc)
          :error -> error(:invalid_pagination, env)
        end

      {:ok, %Tesla.Env{status: status} = env} when status in 200..299 ->
        error(:invalid_response, env)

      other ->
        handle_response(other, [])
    end
  end

  defp next_page(nil, _page, _url), do: :done
  defp next_page(%{"next" => nil}, _page, _url), do: :done

  defp next_page(%{"next" => value}, page, url) do
    case page_number(value, url) do
      next when is_integer(next) and next > page and next <= @max_page -> {:next, next}
      _ -> :error
    end
  end

  defp next_page(%{}, _page, _url), do: :done
  defp next_page(_pagination, _page, _url), do: :error

  defp page_number(value, _url) when is_integer(value), do: value

  defp page_number(value, url) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> page_from_link(URI.parse(value), URI.parse(url))
    end
  rescue
    ArgumentError -> nil
  end

  defp page_number(_value, _url), do: nil

  # 不直接跟隨上游網址；僅從同一端點擷取頁碼。
  defp page_from_link(
         %URI{authority: nil, scheme: nil, path: path, query: query, fragment: nil},
         _base
       )
       when path in [nil, @vehicles_path],
       do: page_from_query(query)

  defp page_from_link(
         %URI{
           scheme: scheme,
           host: host,
           port: port,
           path: @vehicles_path,
           query: query,
           userinfo: nil,
           fragment: nil
         },
         %URI{scheme: scheme, host: host, port: port}
       ),
       do: page_from_query(query)

  defp page_from_link(_link, _base), do: nil

  defp page_from_query(query) when is_binary(query) do
    with %{"page" => page} <- URI.decode_query(query),
         {number, ""} <- Integer.parse(page),
         do: number
  end

  defp page_from_query(_query), do: nil

  def get(%Auth{} = auth, vin) do
    allow_location? = Auth.has_scope?(auth, "vehicle_location")

    TeslaApi.get(vehicle_path(vin), opts: [access_token: auth.token])
    |> Usage.observe(:vehicle)
    |> handle_response(transform: &restrict_location(result(&1), allow_location?))
  end

  @doc "以 VIN 取得車輛資料；已知單車無定位權限時可傳入 `include_location: false`。"
  def get_with_state(%Auth{} = auth, vin, opts \\ []) do
    include_location? =
      Keyword.get(opts, :include_location, true) == true and
        Auth.has_scope?(auth, "vehicle_location")

    endpoints =
      if(include_location?, do: @data_endpoints <> ";location_data", else: @data_endpoints)

    TeslaApi.get(
      vehicle_path(vin) <> "/vehicle_data",
      query: [endpoints: endpoints],
      opts: [access_token: auth.token]
    )
    |> Usage.observe(:vehicle_data)
    |> handle_response(
      transform: &restrict_location(result(&1), include_location?),
      location_requested: include_location?
    )
  end

  defp vehicle_path(vin),
    do: @vehicles_path <> "/" <> URI.encode(to_string(vin), &URI.char_unreserved?/1)

  defp restrict_location(%__MODULE__{hide_private: false} = vehicle, true), do: vehicle

  defp restrict_location(%__MODULE__{drive_state: %Drive{} = drive} = vehicle, _permitted) do
    %__MODULE__{
      vehicle
      | drive_state: %Drive{
          power: drive.power,
          shift_state: drive.shift_state,
          speed: drive.speed,
          timestamp: drive.timestamp
        }
    }
  end

  defp restrict_location(%__MODULE__{} = vehicle, _permitted), do: vehicle

  def list_result(vehicles) do
    for %{"vin" => vin} = vehicle <- vehicles, is_binary(vin) and vin != "", do: result(vehicle)
  end

  def result(v) do
    %__MODULE__{
      id: v["id"],
      vehicle_id: v["vehicle_id"],
      vin: v["vin"],
      tokens: v["tokens"],
      state: v["state"] || "unknown",
      option_codes: String.split(v["option_codes"] || "", ","),
      in_service: v["in_service"],
      hide_private: match?(%{"granular_access" => %{"hide_private" => true}}, v),
      display_name: get_in(v, ["vehicle_state", "vehicle_name"]) || v["display_name"],
      color: v["color"],
      calendar_enabled: v["calendar_enabled"],
      backseat_token: v["backseat_token"],
      backseat_token_updated_at: v["backseat_token_updated_at"],
      api_version: v["api_version"],
      charge_state: if(v["charge_state"], do: Charge.result(v["charge_state"])),
      climate_state: if(v["climate_state"], do: Climate.result(v["climate_state"])),
      drive_state: if(v["drive_state"], do: Drive.result(v["drive_state"])),
      vehicle_config: if(v["vehicle_config"], do: VehicleConfig.result(v["vehicle_config"])),
      vehicle_state: if(v["vehicle_state"], do: VehicleState.result(v["vehicle_state"]))
    }
  end

  @http_errors %{
    401 => :unauthorized,
    402 => :payment_required,
    404 => :vehicle_not_found,
    405 => :vehicle_in_service,
    408 => :vehicle_unavailable,
    412 => :partner_not_registered,
    421 => :incorrect_region,
    504 => :timeout
  }

  defp handle_response({:ok, %Tesla.Env{status: status, body: %{"response" => res}}}, opts)
       when status in 200..299 and is_map(res) do
    transform = Keyword.get(opts, :transform, & &1)
    {:ok, transform.(res)}
  end

  defp handle_response(
         {:ok,
          %Tesla.Env{status: 403, body: %{"error" => "account disabled: EXCEEDED_LIMIT"}} = env},
         _opts
       ) do
    # 保留既有的額度用盡退避，並尊重上游指定的更長等待時間。
    error(:too_many_requests, env, max(900, retry_after(env.headers)))
  end

  defp handle_response({:ok, %Tesla.Env{status: 403, body: body} = env}, opts) do
    if opts[:location_requested] == true and location_denied?(body) do
      error(:location_access_denied, env)
    else
      error(:forbidden, env)
    end
  end

  defp handle_response({:ok, %Tesla.Env{status: 429, headers: headers} = env}, _opts) do
    error(:too_many_requests, env, retry_after(headers))
  end

  defp handle_response({:ok, %Tesla.Env{status: status} = env}, _opts) when status in 200..299,
    do: error(:invalid_response, env)

  defp handle_response({:ok, %Tesla.Env{status: status} = env}, _opts),
    do: error(Map.get(@http_errors, status, :unknown), env)

  defp handle_response({:error, reason}, _opts) when is_atom(reason) do
    {:error, %Error{reason: reason}}
  end

  defp handle_response({:error, _reason}, _opts) do
    {:error, %Error{reason: :unknown}}
  end

  defp retry_after(headers) do
    now = System.system_time(:second)

    delays =
      for {key, value} <- headers,
          is_binary(key) and is_binary(value),
          kind = retry_header_kind(String.downcase(key)),
          delay = delay_seconds(value, now, kind),
          do: delay

    Enum.max(delays, fn -> 300 end)
  end

  defp retry_header_kind("retry-after"), do: :delay
  defp retry_header_kind("ratelimit-reset"), do: :reset

  defp retry_header_kind("ratelimit-" <> bucket) do
    if String.ends_with?(bucket, "-reset"), do: :reset
  end

  defp retry_header_kind(_key), do: nil

  defp delay_seconds(value, now, kind) when byte_size(value) <= 128 do
    value = String.trim(value)

    case Integer.parse(value) do
      # Reset 也有使用 Unix 秒時間點的回應；Retry-After 的數字一律是等候秒數。
      {unix, ""} when kind == :reset and unix >= 1_000_000_000 -> valid_delay(unix - now)
      {seconds, ""} -> valid_delay(seconds)
      _ -> http_date_delay(value, now)
    end
  rescue
    _ in [ArgumentError, FunctionClauseError] -> nil
  end

  defp delay_seconds(_value, _now, _kind), do: nil

  defp http_date_delay(value, now) do
    with {_, _} = datetime <- :httpd_util.convert_request_date(String.to_charlist(value)),
         {:ok, datetime} <- NaiveDateTime.from_erl(datetime) do
      seconds = datetime |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
      valid_delay(seconds - now)
    else
      _ -> nil
    end
  end

  # 不採用無法安全轉成排程時間的異常值；零秒也避免無間隔重試。
  defp valid_delay(seconds) when seconds in 0..2_147_483_647, do: max(1, seconds)
  defp valid_delay(_seconds), do: nil

  defp location_denied?(%{} = body) do
    code =
      case body["error"] do
        %{"message" => message} -> message
        value -> value
      end

    text =
      [code, body["error_description"], body["message"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
      |> String.downcase()
      |> String.replace("_", " ")

    String.contains?(text, ["location access not granted", "location access denied"]) or
      (String.contains?(text, ["vehicle location", "location data"]) and
         String.contains?(text, ["scope", "not granted", "denied", "not authorized"]))
  end

  defp location_denied?(_body), do: false

  defp error(reason, env, message \\ nil) do
    {:error, Error.redacted(%Error{reason: reason, env: env, message: message})}
  end
end
