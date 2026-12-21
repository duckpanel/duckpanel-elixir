defmodule Duckpanel.LimiterTest do
  use ExUnit.Case
  alias Duckpanel.Limiter

  test "sliding window and repeats" do
    s =
      Enum.reduce(0..4, %{}, fn i, s ->
        {:send, 0, s} = Limiter.admit(s, :a, i)
        s
      end)

    {:drop, s} = Limiter.admit(s, :a, 59_998)
    {:drop, s} = Limiter.admit(s, :a, 59_999)
    {:send, 2, s} = Limiter.admit(s, :a, 60_000)
    assert {:drop, _} = Limiter.admit(s, :a, 60_000)
  end

  test "evicts least recently seen then clears expired keys" do
    s =
      Enum.reduce(1..1000, %{}, fn i, s ->
        {:send, 0, s} = Limiter.admit(s, i, i)
        s
      end)

    {:send, 0, s} = Limiter.admit(s, 1, 1001)
    {:send, 0, s} = Limiter.admit(s, :new, 1002)
    assert map_size(s) == 1000
    refute Map.has_key?(s, 2)
    {:send, 0, s} = Limiter.admit(s, :next, 61_001)
    assert map_size(s) == 2
  end
end
