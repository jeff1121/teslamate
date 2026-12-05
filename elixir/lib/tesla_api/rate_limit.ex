defmodule TeslaApi.RateLimit do
  @moduledoc false

  @default_delay 300
  @max_delay 2_147_483_647

  def retry_after(headers) do
    headers
    |> fields([:retry_after, :reset])
    |> Map.values()
    |> Enum.max(fn -> @default_delay end)
  end

  # 摘要的 reset 與排程一致，統一為接到回應後仍需等待的秒數。
  def summary(headers), do: fields(headers, [:limit, :remaining, :reset])

  defp fields(headers, wanted) do
    now = System.system_time(:second)

    Enum.reduce(headers, %{}, fn
      {name, value}, acc when is_binary(name) and is_binary(value) and byte_size(value) <= 128 ->
        with true <- String.valid?(name) and String.valid?(value),
             kind when not is_nil(kind) <- header_kind(String.downcase(name)),
             true <- kind in wanted,
             number when is_integer(number) <- parse_value(String.trim(value), now, kind) do
          Map.update(acc, kind, number, &stricter(kind, number, &1))
        else
          _ -> acc
        end

      _header, acc ->
        acc
    end)
  end

  defp header_kind("retry-after"), do: :retry_after

  defp header_kind("ratelimit-" <> name) do
    cond do
      name == "limit" or String.ends_with?(name, "-limit") -> :limit
      name == "remaining" or String.ends_with?(name, "-remaining") -> :remaining
      name == "reset" or String.ends_with?(name, "-reset") -> :reset
      true -> nil
    end
  end

  defp header_kind(_name), do: nil

  defp parse_value(value, now, kind) do
    case Integer.parse(value) do
      {number, ""} when kind in [:limit, :remaining] and number >= 0 -> number
      # Reset 也有 Unix 秒時間點的表示；Retry-After 的數字一律為等候秒數。
      {unix, ""} when kind == :reset and unix >= 1_000_000_000 -> valid_delay(unix - now)
      {seconds, ""} when kind in [:reset, :retry_after] -> valid_delay(seconds)
      _ when kind in [:reset, :retry_after] -> http_date_delay(value, now)
      _ -> nil
    end
  rescue
    _ in [ArgumentError, FunctionClauseError] -> nil
  end

  defp http_date_delay(value, now) do
    with {_, _} = datetime <- :httpd_util.convert_request_date(String.to_charlist(value)),
         {:ok, datetime} <- NaiveDateTime.from_erl(datetime) do
      seconds = datetime |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
      valid_delay(seconds - now)
    else
      _ -> nil
    end
  end

  # 有界的等候時間可安全轉為 OTP 排程；零秒亦留一秒，避免立即連發請求。
  defp valid_delay(seconds) when seconds in 0..@max_delay, do: max(1, seconds)
  defp valid_delay(_seconds), do: nil

  defp stricter(kind, left, right) when kind in [:reset, :retry_after], do: max(left, right)
  defp stricter(_kind, left, right), do: min(left, right)
end
