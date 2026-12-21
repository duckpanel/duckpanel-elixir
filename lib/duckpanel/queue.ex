defmodule Duckpanel.Queue do
  @moduledoc false
  alias Duckpanel.Wire

  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<x::binary-size(8), y::binary-size(4), z::binary-size(4), w::binary-size(4), v::binary>> =
      Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([x, y, z, w, v], "-")
  end

  def push(s, event) do
    s = trim(%{s | events: s.events ++ [event]})
    if length(s.events) >= s.flush_at, do: build(s), else: s
  end

  defp trim(s) do
    count = Enum.reduce(s.batches, length(s.events), &(&1.count + &2))
    if count > s.max_queued_events, do: trim(evict(s)), else: s
  end

  defp evict(%{batches: [b | rest]} = s) do
    if b[:retry_timer], do: Process.cancel_timer(b.retry_timer)
    %{s | batches: rest, dropped: s.dropped + b.count}
  end

  defp evict(s), do: %{s | events: tl(s.events), dropped: s.dropped + 1}
  def build(%{events: []} = s), do: s

  def build(s) do
    {events, rest} = Enum.split(s.events, s.flush_at)
    id = uuid()
    body = Wire.encode(Wire.batch(id, events, s.dropped))
    batch = %{id: id, body: body, count: length(events), attempts: 0, due: true}
    build(%{s | events: rest, batches: s.batches ++ [batch], dropped: 0})
  end
end
