defmodule Duckpanel.Limiter do
  @moduledoc false
  def admit(keys, key, now) do
    keys =
      if map_size(keys) >= 1000 and not Map.has_key?(keys, key), do: prune(keys, now), else: keys

    {times, repeats, _} = Map.get(keys, key, {[], 0, nil})
    active = Enum.filter(times, &(&1 > now - 60_000))
    seen = System.unique_integer([:monotonic])

    if length(active) >= 5 do
      {:drop, Map.put(keys, key, {active, repeats + 1, seen})}
    else
      {:send, repeats, Map.put(keys, key, {[now | active], 0, seen})}
    end
  end

  defp prune(keys, now) do
    live = Map.reject(keys, fn {_, {[latest | _], _, _}} -> latest <= now - 60_000 end)

    if map_size(live) < 1000 do
      live
    else
      {oldest, _} = Enum.min_by(live, fn {_, {_, _, seen}} -> seen end)
      Map.delete(live, oldest)
    end
  end
end
