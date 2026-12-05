defmodule TeslaApi.Stream.Data do
  @moduledoc """
  車輛狀態機使用的聚合觀測。車速為 mph，里程與續航為英里，缺少的欄位以 nil 表示。

  `observed` 標記本幀實際觀測到的欄位集合：

    * `nil`（預設）：局部觀測，僅非 `nil` 欄位視為本幀觀測值，避免覆寫既有的 REST 車況。
    * `:all`：完整快照（相容既有特徵化重播夾具），所有欄位含 `nil` 皆視為觀測值。
    * 欄位清單或 `MapSet`：僅列入的欄位（含明確清除為 `nil` 者）視為本幀觀測值。
  """

  defstruct ~w(time speed odometer soc elevation est_heading est_lat est_lng power shift_state range
               est_range heading)a ++ [observed: nil]

  @doc "回傳指定欄位在本幀是否屬於實際觀測值。"
  def observed?(%__MODULE__{observed: :all}, _field), do: true

  def observed?(%__MODULE__{observed: nil} = frame, field),
    do: not is_nil(Map.fetch!(frame, field))

  def observed?(%__MODULE__{observed: observed}, field) when is_list(observed),
    do: field in observed

  def observed?(%__MODULE__{observed: %MapSet{} = observed}, field),
    do: MapSet.member?(observed, field)

  @doc "從局部觀測的已觀測欄位清單中移除指定欄位。"
  def drop_observed(%__MODULE__{observed: observed} = frame, fields) when is_list(observed),
    do: %__MODULE__{frame | observed: Enum.reject(observed, &(&1 in fields))}

  def drop_observed(%__MODULE__{observed: %MapSet{} = observed} = frame, fields),
    do: %__MODULE__{frame | observed: Enum.reduce(fields, observed, &MapSet.delete(&2, &1))}

  def drop_observed(%__MODULE__{} = frame, _fields), do: frame
end
