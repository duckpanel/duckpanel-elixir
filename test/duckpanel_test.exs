defmodule DuckpanelTest do
  use ExUnit.Case, async: true

  test "SDK metadata" do
    assert Duckpanel.sdk_name() == "elixir"
    assert Duckpanel.version() == "0.1.0"
  end
end
