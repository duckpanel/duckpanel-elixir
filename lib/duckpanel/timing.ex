defmodule Duckpanel.Timing do
  @moduledoc false
  alias Duckpanel.Validation

  def clock(opts),
    do: Keyword.get(opts, :clock, fn -> System.monotonic_time(:microsecond) / 1000 end)

  def duration_ms(start, now) do
    ms = floor(now - start + 0.5)
    if ms in 0..86_400_000, do: ms
  end

  def properties(auto, props, name, ms) do
    with :ok <- Validation.track("$timing", props),
         caller = Map.new(props, fn {k, v} -> {to_string(k), v} end),
         false <- Enum.any?(Map.keys(caller), &String.starts_with?(&1, "$")),
         merged =
           auto
           |> Map.merge(caller)
           |> Map.put("$name", name)
           |> Map.put("$duration_ms", ms),
         :ok <- Validation.track("$timing", merged) do
      {:ok, merged}
    else
      true -> {:error, "reserved timer property"}
      {:error, _} = error -> error
    end
  end
end
