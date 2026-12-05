defmodule TeslaApi.Stream.Data do
  @moduledoc "車輛狀態機使用的聚合觀測。車速為 mph，里程與續航為英里，缺少的欄位以 nil 表示。"

  defstruct ~w(time speed odometer soc elevation est_heading est_lat est_lng power shift_state range
               est_range heading)a
end
