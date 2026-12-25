defmodule Duckpanel.Storage do
  @moduledoc false
  alias Duckpanel.Wire

  def path(opts) do
    dir =
      Keyword.get_lazy(opts, :storage_directory, fn ->
        :filename.basedir(:user_data, "duckpanel")
      end)

    key = opts[:project_key]

    input =
      case opts[:name] do
        name when name in [nil, Duckpanel] -> key
        name -> [Atom.to_string(name), 0, key]
      end

    id = Base.encode16(:crypto.hash(:sha256, input), case: :lower)
    Path.join(dir, id <> ".json")
  end

  def load(path, logger) do
    empty = %{events: [], batches: [], dropped: 0, sequence: 0}

    case File.read(path) do
      {:error, :enoent} -> empty
      {:ok, data} -> decode(data)
      _ -> raise "read failed"
    end
  rescue
    _ ->
      Duckpanel.warn(logger, "unreadable state, starting empty")
      %{events: [], batches: [], dropped: 0, sequence: 0}
  end

  defp decode(data) do
    %{"events" => events, "batches" => batches, "dropped" => d} = saved = :json.decode(data)
    true = is_list(events) and is_list(batches) and is_integer(d) and d >= 0

    true =
      Enum.all?(
        events,
        &match?(%{"event" => _, "props" => _, "distinct_id" => _, "time" => _}, &1)
      )

    sequence = Map.get(saved, "sequence", 0)
    true = is_integer(sequence) and sequence >= 0
    choice = saved["choice"]
    true = choice in [nil, :null, true, false]
    groups = Map.get(saved, "groups", %{})
    super = Map.get(saved, "super", %{})
    true = is_map(super)

    for k <- ["anon", "distinct_id"],
        Map.has_key?(saved, k),
        do: true = is_binary(saved[k]) and saved[k] != ""

    %{
      sample: valid_sample(saved["sample"]),
      sequence: sequence,
      choice: choice,
      groups: if(Duckpanel.Validation.groups?(groups), do: groups, else: %{}),
      super: super,
      anon: saved["anon"],
      distinct_id: saved["distinct_id"],
      events: events,
      batches: Enum.map(batches, &restore/1),
      dropped: d
    }
  end

  defp valid_sample(value) when is_float(value) and value >= 0 and value < 1, do: value
  defp valid_sample(_), do: nil

  defp restore(%{"body" => body, "attempts" => n}) when is_integer(n) and n >= 0 do
    %{"batch_id" => id, "events" => events} = :json.decode(body)
    %{body: body, id: id, count: length(events), attempts: n, due: true}
  end

  def append(%{journal_disabled: true} = s, event),
    do: checkpoint(%{s | sequence: s.sequence + 1}, event)

  def append(s, event) do
    next = %{s | sequence: s.sequence + 1}
    line = [Wire.encode([next.sequence, event]), "\n"]

    case File.write(s.path <> ".journal", line, [:append, :raw]) do
      :ok ->
        checkpoint(next, event)

      _ ->
        Duckpanel.warn(s.logger, "cannot append event journal")
        save(next)
    end
  end

  # Freeze a newly built batch ID before starting its HTTP request.
  defp checkpoint(%{events: []} = s, _), do: save(s)
  defp checkpoint(s, %{"event" => "$identify"}), do: save(s)
  defp checkpoint(s, _), do: schedule(s)

  def replay(s) do
    case File.read(s.path <> ".journal") do
      {:ok, bytes} ->
        lines = :binary.split(bytes, "\n", [:global])
        {complete, [tail]} = Enum.split(lines, -1)
        restored = Enum.reduce(complete, s, &restore_line/2)
        repair_tail(restored, bytes, tail)

      {:error, :enoent} ->
        s

      _ ->
        Duckpanel.warn(s.logger, "cannot read event journal")
        s
    end
  end

  # The startup snapshot may fail, so leave a clean boundary for the next append.
  defp repair_tail(s, _, ""), do: s

  defp repair_tail(s, bytes, tail) do
    path = s.path <> ".journal"
    tmp = path <> ".tmp"
    prefix = binary_part(bytes, 0, byte_size(bytes) - byte_size(tail))

    with :ok <- File.write(tmp, prefix),
         :ok <- File.rename(tmp, path) do
      s
    else
      _ ->
        File.rm(tmp)
        Duckpanel.warn(s.logger, "cannot repair event journal")
        Map.put(s, :journal_disabled, true)
    end
  end

  # A kill after rename can leave entries already included in the snapshot.
  defp restore_line(line, s) do
    [n, %{"event" => _, "time" => _, "props" => _, "distinct_id" => _} = event] =
      :json.decode(line)

    true = is_integer(n)
    if n > s.sequence, do: Duckpanel.Queue.push(%{s | sequence: n}, event), else: s
  rescue
    _ ->
      Duckpanel.warn(s.logger, "unreadable journal entry")
      s
  end

  defp schedule(%{save_timer: nil} = s),
    do: %{s | save_timer: :erlang.start_timer(100, self(), :save)}

  # A busy mailbox can delay the timer message behind a burst of casts.
  defp schedule(s) do
    if Process.read_timer(s.save_timer), do: s, else: save(s)
  end

  def save(s) do
    if s.save_timer, do: Process.cancel_timer(s.save_timer)

    with :ok <- snapshot(s),
         :ok <- File.write(s.path <> ".journal", "") do
      :ok
    else
      _ -> Duckpanel.warn(s.logger, "cannot save state")
    end

    %{s | save_timer: nil}
  end

  def snapshot(s) do
    tmp = s.path <> ".tmp"

    data =
      Wire.encode(
        Map.take(s, [
          :sample,
          :sequence,
          :events,
          :batches,
          :dropped,
          :choice,
          :super,
          :groups,
          :anon,
          :distinct_id
        ])
      )

    with :ok <- File.mkdir_p(Path.dirname(s.path)),
         :ok <- File.write(tmp, data) do
      File.rename(tmp, s.path)
    end
  end
end
