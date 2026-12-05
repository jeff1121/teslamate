defmodule FleetJWT do
  @moduledoc """
  組出測試用的假 Fleet JWT。

  簽章是固定的假值，任何環節都不會驗證簽章；只用於餵給純解碼流程。
  """

  @na "https://fleet-api.prd.na.vn.cloud.tesla.com"
  @eu "https://fleet-api.prd.eu.vn.cloud.tesla.com"
  @cn "https://fleet-api.prd.cn.vn.cloud.tesla.cn"

  def na, do: @na
  def eu, do: @eu
  def cn, do: @cn

  @doc "預設是一枚北美、含 `vehicle_device_data` 的 Fleet 權杖；`claims` 會覆蓋或補上欄位。"
  def build(claims \\ %{}) do
    payload =
      %{
        "iss" => "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3",
        "aud" => [@na, "https://auth.tesla.com/nxoauth2/v3/fake"],
        "scp" => ["openid", "offline_access", "vehicle_device_data"],
        "ou_code" => "NA",
        "exp" => 4_102_444_800
      }
      |> Map.merge(Map.new(claims))
      |> Enum.reject(fn {_key, value} -> value == :drop end)
      |> Map.new()

    assemble(%{"alg" => "ES256", "typ" => "JWT"}, payload)
  end

  @doc "以任意的標頭與 payload（可為非 JSON 內容）組出三段式字串。"
  def assemble(header, payload, signature \\ "fake-signature") do
    Enum.join(
      [segment(header), segment(payload), Base.url_encode64(signature, padding: false)],
      "."
    )
  end

  defp segment(value) when is_binary(value), do: Base.url_encode64(value, padding: false)
  defp segment(value), do: value |> Jason.encode!() |> segment()
end
