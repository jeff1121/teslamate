defmodule TeslaMate.VehicleCase.FleetPollingClock do
  @moduledoc """
  測試時鐘：讓「閒置門檻」與「輪詢次數」維持 Fleet 輪詢調整前的比例。

  Fleet 輪詢把一般輪詢預設由 15 秒放寬為 60 秒（4 倍），但車輛閒置多久才休眠
  （串流 3 分鐘、或車輛設定的分鐘數）仍以時間計。在 `Clock.Scaled`（1 秒＝1 毫秒）
  下，這個門檻原本約等於 6 次輪詢，調整後不到 2 次輪詢：「先持續上線、再休眠」
  的情境於是走不到。

  本時鐘只把「兩個時間點的距離」放慢為 1/4，讓門檻重新約等於 6 次輪詢；
  現在時間與輪詢間隔（`fetch_timeout/2`）都和 `Clock.Scaled` 相同，生產程式不受影響。
  只在依賴這個比例的情境以 `deps_clock:` 選用，不全域改動時間或拉長逾時。
  """

  @behaviour TeslaMate.Vehicles.Vehicle.Clock

  # 一般輪詢預設的放寬倍數：15 秒 → 60 秒。
  @slowdown 4

  @impl true
  def utc_now, do: DateTime.utc_now()

  @impl true
  def diff_seconds(a, b), do: div(DateTime.diff(a, b, :millisecond), @slowdown)

  @impl true
  def fetch_timeout(n, _unit), do: round(n)
end
