defmodule Duckpanel.TTL do
  @moduledoc false
  @warning "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored"
  @parts ~w(months weeks days)

  def validate(value, time) when is_non_struct_map(value) and map_size(value) in 1..3 do
    if Enum.all?(value, &part?/1) do
      ttl = Map.new(value, fn {k, v} -> {to_string(k), trunc(v)} end)

      if map_size(ttl) == map_size(value) and days(ttl, time) in 1..3650,
        do: {:ok, ttl},
        else: {:error, @warning}
    else
      {:error, @warning}
    end
  end

  def validate(_, _), do: {:error, @warning}

  defp part?({key, n}) when is_atom(key), do: part?({Atom.to_string(key), n})

  defp part?({key, n}) do
    limit = if key == "months", do: 120, else: 3650
    key in @parts and is_number(n) and n >= 0 and n <= limit and trunc(n) == n
  end

  # The raw conversion is also used by the contract's ttl_days command.
  def days(ttl, time) do
    date = time |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()
    target = Date.shift(date, month: Map.get(ttl, "months", 0))
    Date.diff(target, date) + 7 * Map.get(ttl, "weeks", 0) + Map.get(ttl, "days", 0)
  end

  def event_days(ttl, time), do: min(3650, days(ttl, time))
end
