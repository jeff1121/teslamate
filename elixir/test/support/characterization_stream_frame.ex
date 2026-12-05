defmodule TeslaMate.Characterization.StreamFrame do
  @moduledoc "將既有特徵化 CSV 夾具轉為標準串流觀測；正式遙測不使用此格式。"

  alias TeslaApi.Stream.Data

  @columns ~w(speed odometer soc elevation est_heading est_lat est_lng power shift_state range
              est_range heading)a
  @floats [:odometer, :est_lat, :est_lng]

  # 有些夾具故意模擬丟棄的觀測。即使觀測未送到車輛，也必須推進重播的時鐘。
  def decode!(value) do
    [timestamp | observations] = String.split(value, ",")
    time = timestamp |> String.to_integer() |> DateTime.from_unix!(:millisecond)

    fields =
      Map.new(Enum.zip(@columns, observations), fn {key, raw} -> {key, cast(key, raw)} end)

    frame = struct!(Data, fields |> Map.put(:time, time) |> Map.put(:observed, :all))
    {:frame, if(valid?(frame), do: frame), time}
  end

  defp cast(_key, ""), do: nil
  defp cast(:shift_state, raw), do: raw
  defp cast(key, raw) when key in @floats, do: parse(Float.parse(raw))
  defp cast(_key, raw), do: parse(Integer.parse(raw))

  defp parse({number, ""}), do: number
  defp parse(_other), do: nil

  defp valid?(%Data{shift_state: gear, est_lat: lat, est_lng: lng}) do
    gear in [nil, "D", "R", "N", "P"] and within?(lat, 90) and within?(lng, 180)
  end

  defp within?(nil, _limit), do: true
  defp within?(number, limit), do: abs(number) <= limit
end
