defmodule VehicleMock do
  alias TeslaMate.Vehicles.Vehicle

  def child_spec(arg) do
    arg =
      arg
      |> Keyword.put(:deps_api, {ApiMock, :api_vehicle})
      |> Keyword.put(:deps_telemetry, {TelemetryMock, :default})

    %{
      id: :"#{VehicleMock}_#{Keyword.fetch!(arg, :car).id}",
      start: {Vehicle, :start_link, [arg]}
    }
  end
end
