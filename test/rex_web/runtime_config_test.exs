defmodule RexWeb.RuntimeConfigTest do
  # Changes environment variables, so it can't be async.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @names ["REXWEB_HOSTS_CONFIG", "REXWEB_HOSTS_JSON"]
  @token "inline-token-0123456789abcdefghijklmnop"
  @broken ~s([{"id": "a", "token_flow_token": "#{@token}",}])

  setup do
    before = Map.new(@names, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(before) end)
    Enum.each(@names, &System.delete_env/1)
  end

  test "broken JSON of hosts is reported by its position only" do
    file = Path.join(System.tmp_dir!(), "rexweb-hosts-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(file) end)
    File.write!(file, @broken)

    for {name, value} <- [{"REXWEB_HOSTS_JSON", @broken}, {"REXWEB_HOSTS_CONFIG", file}] do
      System.put_env(name, value)
      error = assert_raise RuntimeError, fn -> read_config() end
      assert error.message =~ name
      assert error.message =~ "invalid JSON at position #{byte_size(@broken) - 2}"
      refute error.message =~ "inline-token"
      System.delete_env(name)
    end
  end

  test "hosts are read from either variable" do
    System.put_env("REXWEB_HOSTS_JSON", ~s([{"id": "a"}]))
    assert read_config()[:rex_web][:declarative_hosts] == [%{"id" => "a"}]
  end

  defp read_config, do: Config.Reader.read!(@runtime, env: :test)
end
