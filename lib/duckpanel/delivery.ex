defmodule Duckpanel.Delivery do
  @moduledoc false
  alias Duckpanel.{Transport, TTL}

  def clamp(opts, key, default, low, high) do
    n = Keyword.get(opts, key, default)

    if is_integer(n) and n in low..high do
      n
    else
      Duckpanel.warn(opts[:logger], "invalid #{key}, clamped")
      if is_number(n), do: min(high, max(low, trunc(n))), else: default
    end
  end

  def ttl(opts, time, default, logger) do
    case Keyword.fetch(opts, :ttl) do
      :error ->
        default

      {:ok, value} ->
        case TTL.validate(value, time) do
          {:ok, t} ->
            t

          {:error, msg} ->
            Duckpanel.warn(logger, msg)
            default
        end
    end
  end

  def lifetime(s, name, opts, time) do
    own = unless String.starts_with?(name, "$"), do: ttl(opts, time, nil, s.logger)

    [s.ttl, own]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&TTL.event_days(&1, time))
    |> Enum.min(fn -> nil end)
  end

  def pump(%{flight: nil} = s) do
    case Enum.find(s.batches, & &1.due) do
      nil ->
        Enum.each(s.waiters, &GenServer.reply(&1, :ok))
        %{s | waiters: []}

      b ->
        %{url: url, request_timeout: timeout} = s
        {pid, ref} = spawn_monitor(fn -> exit(Transport.post(url, b.body, timeout)) end)
        Map.merge(s, %{flight: {ref, b.id}, worker: pid})
    end
  end

  def pump(s), do: s

  def complete_request(s, id, result, mode \\ :persistent) do
    batches =
      Enum.flat_map(s.batches, fn b -> complete(b, id, result, mode == :memory) end)

    %{s | flight: nil, batches: batches}
  end

  defp complete(%{id: id}, id, :done, _), do: []

  defp complete(%{id: id} = b, id, _, server) do
    delay = Transport.delay(b.attempts)
    timer = Process.send_after(self(), {:retry, b.id}, delay)
    b = %{b | due: false, attempts: b.attempts + 1}
    [if(server, do: Map.put(b, :retry_timer, timer), else: b)]
  end

  defp complete(b, _, _, _), do: [b]

  def retry(s, id) do
    batches = Enum.map(s.batches, fn b -> if b.id == id, do: %{b | due: true}, else: b end)
    pump(%{s | batches: batches})
  end
end
