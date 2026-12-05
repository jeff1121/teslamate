defmodule TeslaMate.FleetTelemetry.Signals do
  @moduledoc false

  # 遙測欄位名稱 → 快取鍵。名稱一律以編譯期對照表比對，不會由外部字串建立 atom。
  @fields %{
    "VehicleSpeed" => :speed,
    "Odometer" => :odometer,
    "Soc" => :soc,
    "RatedRange" => :rated_range,
    "IdealBatteryRange" => :ideal_range,
    "EstBatteryRange" => :est_range,
    "GpsHeading" => :heading,
    "Location" => :location,
    "Gear" => :gear,
    "PackVoltage" => :pack_voltage,
    "PackCurrent" => :pack_current,
    "ACChargingPower" => :ac_power,
    "DCChargingPower" => :dc_power
  }

  # Gear 的列舉值；Tesla 以 `ShiftStateD` 這類名稱送出，其餘值（含 SNA、Invalid）視為無檔位。
  @gears %{
    "ShiftStateD" => "D",
    "ShiftStateR" => "R",
    "ShiftStateN" => "N",
    "ShiftStateP" => "P",
    "D" => "D",
    "R" => "R",
    "N" => "N",
    "P" => "P"
  }

  # 數值上限留足車況餘裕，但不可超出儲存範圍：車速換算後與功率須落在 smallint，
  # 續航換成公里後須落在 numeric(6,2)。電壓與電流相乘後至多 30,000 kW。
  @max_numeric_value 1_000_000_000
  @range_bounds {0, 6_000}
  @charging_power_bounds {0, 30_000}
  @bounds %{
    speed: {0, 500},
    soc: {0, 100},
    heading: {0, 360},
    odometer: {0, @max_numeric_value},
    rated_range: @range_bounds,
    ideal_range: @range_bounds,
    est_range: @range_bounds,
    pack_voltage: {0, 5_000},
    pack_current: {-6_000, 6_000},
    ac_power: @charging_power_bounds,
    dc_power: @charging_power_bounds
  }

  @doc """
  解碼單一欄位的 JSON 值。

    * `{:ok, key, value}`：寫入快取（`nil` 代表清除）。
    * `:discard`：欄位已知但值異常，保留快取原值。
    * `:ignore`：不支援的欄位。
  """
  def decode(field, json) when is_binary(field) do
    case Map.fetch(@fields, field) do
      {:ok, key} -> decode_value(key, json)
      :error -> :ignore
    end
  end

  @doc """
  以快取的最近欄位組成 `%TeslaApi.Stream.Data{}`。

  速度（mph）與里程（mile）沿用 Tesla 的單位，不在此換算。
  """
  def stream_data(fields, time) do
    heading = fields |> Map.get(:heading) |> heading()
    {lat, lng} = Map.get(fields, :location) || {nil, nil}
    power = fields |> power() |> round_or_nil()

    %TeslaApi.Stream.Data{
      time: time,
      speed: fields |> Map.get(:speed) |> round_or_nil(),
      odometer: Map.get(fields, :odometer),
      soc: fields |> Map.get(:soc) |> round_or_nil(),
      range: (Map.get(fields, :rated_range) || Map.get(fields, :ideal_range)) |> round_or_nil(),
      est_range: fields |> Map.get(:est_range) |> round_or_nil(),
      heading: heading,
      est_heading: heading,
      est_lat: lat,
      est_lng: lng,
      shift_state: Map.get(fields, :gear),
      power: power,
      observed: observed_fields(fields, power)
    }
  end

  defp observed_fields(fields, power) do
    [
      {Map.has_key?(fields, :speed), [:speed]},
      {Map.has_key?(fields, :odometer), [:odometer]},
      {Map.has_key?(fields, :soc), [:soc]},
      {Map.has_key?(fields, :rated_range) or Map.has_key?(fields, :ideal_range), [:range]},
      {Map.has_key?(fields, :est_range), [:est_range]},
      {Map.has_key?(fields, :heading), [:heading, :est_heading]},
      {Map.has_key?(fields, :location), [:est_lat, :est_lng]},
      {Map.has_key?(fields, :gear), [:shift_state]},
      {power_observed?(fields, power), [:power]}
    ]
    |> Enum.flat_map(fn
      {true, keys} -> keys
      {false, _keys} -> []
    end)
  end

  defp power_observed?(_fields, power) when not is_nil(power), do: true

  defp power_observed?(fields, nil) do
    (Map.has_key?(fields, :pack_voltage) and Map.has_key?(fields, :pack_current)) or
      Map.has_key?(fields, :ac_power) or
      Map.has_key?(fields, :dc_power)
  end

  # 功率（kW）：放電為正、充電為負。
  #
  # 電池功率為 `PackVoltage * PackCurrent / 1000`。充電功率（AC 或 DC）大於 0 代表正在充電，
  # 此時以充電功率校正符號，一律輸出為負；沒有電壓電流時以充電功率本身代替。
  # 行駛檔位（D／R／N）不可能充電，所以忽略可能已過期的充電功率。
  # 實車的電流符號與數值待 #14 確認。
  defp power(fields) do
    pack = pack_power(fields)

    case charging_power(fields) do
      charging when charging > 0 ->
        if driving?(fields), do: pack, else: -charging_magnitude(pack, charging)

      _none ->
        pack
    end
  end

  defp pack_power(%{pack_voltage: volts, pack_current: amps})
       when is_number(volts) and is_number(amps),
       do: volts * amps / 1000

  defp pack_power(_fields), do: nil

  defp charging_power(fields) do
    [fields[:ac_power], fields[:dc_power]]
    |> Enum.filter(&is_number/1)
    |> Enum.max(fn -> 0.0 end)
  end

  defp charging_magnitude(pack, _charging) when is_number(pack) and pack != 0, do: abs(pack)
  defp charging_magnitude(_pack, charging), do: charging

  defp driving?(fields), do: fields[:gear] in ["D", "R", "N"]

  defp decode_value(key, nil), do: {:ok, key, nil}

  # 檔位無法辨識時視為無檔位，避免沿用過期的行駛檔位。
  defp decode_value(:gear, gear), do: {:ok, :gear, Map.get(@gears, gear)}

  # Tesla 以 `invalid` 標記無法取得的值，等同清除。
  defp decode_value(:location, %{"invalid" => true}), do: {:ok, :location, nil}

  defp decode_value(:location, %{"latitude" => lat, "longitude" => lng}) do
    with {:ok, lat} <- number(lat),
         {:ok, lng} <- number(lng),
         true <- abs(lat) <= 90 and abs(lng) <= 180 do
      {:ok, :location, {lat, lng}}
    else
      _invalid -> :discard
    end
  end

  defp decode_value(:location, _other), do: :discard

  defp decode_value(key, json) do
    with {:ok, value} <- number(json),
         true <- within?(key, value) do
      {:ok, key, value}
    else
      _invalid -> :discard
    end
  end

  defp number(value) when is_number(value) and abs(value) <= @max_numeric_value,
    do: {:ok, value * 1.0}

  defp number(value) when is_binary(value) do
    case value |> String.trim() |> Float.parse() do
      {float, ""} -> {:ok, float}
      _other -> :error
    end
  end

  defp number(_value), do: :error

  defp within?(key, value) do
    {min, max} = Map.fetch!(@bounds, key)
    value >= min and value <= max
  end

  defp heading(nil), do: nil
  defp heading(degrees), do: rem(round(degrees), 360)

  defp round_or_nil(nil), do: nil
  defp round_or_nil(number), do: round(number)
end
