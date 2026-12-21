defmodule Duckpanel.ValidationTest do
  use ExUnit.Case, async: true
  alias Duckpanel.Validation

  test "names count Unicode codepoints" do
    name = String.duplicate("🙂", 255)
    assert :ok = Validation.track(name, %{})

    for bad <- [name <> "\u0301", "", <<255>>, nil, "$error"] do
      assert {:error, "duckpanel: " <> _} = Validation.track(bad, %{})
    end
  end

  test "counts merged properties" do
    props = Map.new(1..255, &{to_string(&1), true})
    assert :ok = Validation.track("x", props)
    assert {:error, _} = Validation.track("x", Map.put(props, "$platform", "macos"))
  end

  test "serialized UTF-8 bytes include quotes" do
    value = String.duplicate("é", 4095)
    assert :ok = Validation.track("x", %{key: value})
    assert {:error, _} = Validation.track("x", %{key: value <> "a"})
  end

  test "depth counts containers from each property" do
    assert :ok = Validation.track("x", %{key: [%{a: [1]}]})
    assert {:error, _} = Validation.track("x", %{key: [%{a: [[]]}]})
  end

  test "rejects non-finite sentinels and invalid JSON terms" do
    # The BEAM cannot represent IEEE infinities or NaN as floats.
    for value <- [:nan, :infinity, :negative_infinity, <<255>>, self(), {1}, [1 | 2]] do
      assert {:error, "duckpanel: " <> _} = Validation.track("x", %{key: [value]})
    end

    assert :ok = Validation.track("x", %{key: [1.5, nil, false, "NaN"]})
  end
end
