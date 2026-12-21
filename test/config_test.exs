defmodule K6Ex.ConfigTest do
  use ExUnit.Case

  test "explicit settings override profiles and project defaults without mutating them" do
    for {key, value} <- [profiles: [smoke: [vus: 1, duration: "2s"]], timeout: 1234] do
      previous = Application.fetch_env(:k6ex, key)

      on_exit(fn ->
        case previous do
          :error -> Application.delete_env(:k6ex, key)
          {:ok, v} -> Application.put_env(:k6ex, key, v)
        end
      end)

      Application.put_env(:k6ex, key, value)
    end

    assert {:ok, opts} = K6Ex.Config.resolve(profile: "smoke", vus: 4)
    assert {opts[:timeout], opts[:vus], opts[:duration]} == {1234, 4, "2s"}
    assert {:ok, opts} = K6Ex.Config.resolve(profile: :smoke, timeout: 200)
    assert {opts[:timeout], opts[:vus]} == {200, 1}
    assert {:error, %K6Ex.Error{kind: :invalid_options}} = K6Ex.run("missing", profile: "typo")
  end
end
