defmodule TeslaMate.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @runtime_config Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    socket_dir = System.get_env("DATABASE_SOCKET_DIR")
    ignore_module_conflict = Code.get_compiler_option(:ignore_module_conflict)

    # runtime.exs defines the Util module, which reading it again redefines
    Code.put_compiler_option(:ignore_module_conflict, true)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, ignore_module_conflict)

      case socket_dir do
        nil -> System.delete_env("DATABASE_SOCKET_DIR")
        dir -> System.put_env("DATABASE_SOCKET_DIR", dir)
      end
    end)
  end

  describe "Fleet Telemetry 的 MQTT 主機" do
    setup do
      keys = ~w(MQTT_HOST FLEET_TELEMETRY_MQTT_HOST FLEET_TELEMETRY_ENABLED)
      previous = Map.new(keys, &{&1, System.get_env(&1)})

      Enum.each(keys, &System.delete_env/1)
      System.put_env("FLEET_TELEMETRY_ENABLED", "true")

      on_exit(fn ->
        Enum.each(previous, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end)
    end

    test "未設定 MQTT_HOST 時，繼承既有執行期預設主機" do
      config = Config.Reader.read!(@runtime_config, env: :test)

      assert config[:teslamate][:mqtt][:host] == "localhost"
      assert config[:teslamate][TeslaApi.Config].telemetry.host == "localhost"
    end

    test "遙測與對外發布預設使用相同的指定主機" do
      System.put_env("MQTT_HOST", "mqtt.example")
      config = Config.Reader.read!(@runtime_config, env: :test)

      assert config[:teslamate][:mqtt][:host] == "mqtt.example"
      assert config[:teslamate][TeslaApi.Config].telemetry.host == "mqtt.example"
    end
  end

  describe "DATABASE_SOCKET_DIR" do
    test "connects through the socket in the given directory" do
      System.put_env("DATABASE_SOCKET_DIR", "/run/postgresql")

      config = Config.Reader.read!(@runtime_config, env: :test)

      assert config[:teslamate][TeslaMate.Repo][:socket_dir] == "/run/postgresql"
    end

    test "rejects an empty value" do
      System.put_env("DATABASE_SOCKET_DIR", "")

      assert_raise RuntimeError, ~r/DATABASE_SOCKET_DIR must not be empty/, fn ->
        Config.Reader.read!(@runtime_config, env: :test)
      end
    end
  end
end
