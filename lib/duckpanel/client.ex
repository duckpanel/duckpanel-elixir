defmodule Duckpanel.Client do
  @moduledoc false
  use GenServer, restart: :temporary, shutdown: :infinity
  import Duckpanel.Delivery
  alias Duckpanel.{Queue, Storage, Timing, Validation, Wire}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @impl true
  def init(opts) do
    case Duckpanel.Endpoint.resolve(opts[:endpoint], opts[:logger]) do
      nil -> :ignore
      endpoint -> initialize(opts, endpoint)
    end
  end

  defp initialize(opts, endpoint) do
    Process.flag(:trap_exit, true)
    key = Keyword.fetch!(opts, :project_key)
    true = is_binary(key) and key != "" and String.valid?(key)
    path = Storage.path(opts)
    logger = opts[:logger]
    timeout = Keyword.get(opts, :request_timeout, 30_000)
    true = is_integer(timeout) and timeout > 0

    saved = Storage.load(path, logger)
    anon = saved[:anon] || Queue.uuid()
    choice = saved[:choice]
    out = opted_out?(choice, opts)

    s =
      Map.merge(saved, %{
        path: path,
        performance: performance(opts[:performance], logger),
        performance_sample_rate:
          sample_rate(Keyword.get(opts, :performance_sample_rate, 1), logger),
        sample: saved[:sample] || :rand.uniform(),
        logger: logger,
        url: String.to_charlist(endpoint <> Wire.path(key)),
        request_timeout: timeout,
        flush_at: clamp(opts, :flush_at, 50, 1, 500),
        flush_interval: clamp(opts, :flush_interval, 10_000, 1000, 600_000),
        max_queued_events: clamp(opts, :max_queued_events, 10_000, 100, 100_000),
        flight: nil,
        clock: Timing.clock(opts),
        screen: nil,
        timers: %{},
        save_timer: nil,
        waiters: [],
        distinct_id: saved[:distinct_id] || anon,
        anon: anon,
        groups: Map.get(saved, :groups, %{}),
        super: saved[:super] || %{},
        session_id: Queue.uuid(),
        marked: nil,
        last: nil,
        trail: [],
        limits: %{},
        error_opts:
          Keyword.take(opts, [
            :capture_errors,
            :before_send,
            :environment,
            :release,
            :debug_id,
            :update_id
          ]),
        auto: Map.merge(Duckpanel.Metadata.automatic(opts), Duckpanel.Metadata.release(opts)),
        choice: choice,
        out: out,
        ttl: ttl(opts, System.system_time(:millisecond), nil, logger)
      })

    Process.send_after(self(), :tick, s.flush_interval)
    s = if out, do: discard(s), else: Storage.replay(s)
    {:ok, s |> Storage.save() |> pump(), {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, s) do
    if s.error_opts[:capture_errors] === true, do: Duckpanel.CrashHook.subscribe()
    {:noreply, s}
  end

  @defaults Map.new(~w(app_start screen_load web_vitals hangs frames network)a, &{&1, true})
  @keys Map.new(Map.keys(@defaults), &{Atom.to_string(&1), &1})

  defp performance(nil, _), do: @defaults

  defp performance(options, logger) when is_map(options),
    do: performance(Map.to_list(options), logger)

  defp performance(options, logger), do: performance(options, logger, @defaults)

  defp performance([], _, acc), do: acc

  defp performance([{key, value} | rest], logger, acc)
       when is_boolean(value) and is_map_key(@defaults, key),
       do: performance(rest, logger, Map.put(acc, key, value))

  defp performance([{key, value} | rest], logger, acc)
       when is_boolean(value) and is_map_key(@keys, key),
       do: performance(rest, logger, Map.put(acc, @keys[key], value))

  defp performance(_, logger, _) do
    Duckpanel.warn(logger, "invalid performance, using defaults")
    @defaults
  end

  defp sample_rate(rate, logger) when not is_number(rate) do
    Duckpanel.warn(logger, "invalid performance_sample_rate, using 1")
    1
  end

  defp sample_rate(rate, logger) when rate < 0 or rate > 1 do
    Duckpanel.warn(logger, "performance_sample_rate clamped to 0–1")
    rate |> max(0) |> min(1)
  end

  defp sample_rate(rate, _), do: rate

  defp opted_out?(choice, _) when is_boolean(choice), do: choice
  defp opted_out?(_, opts), do: opts[:opt_out_by_default] == true

  @impl true
  def handle_cast(_, %{out: true} = s), do: {:noreply, s}
  def handle_cast(message, s), do: {:noreply, update(message, s)}

  defp update({:group, {type, id, props}, time}, s) do
    groups = if is_nil(id), do: Map.delete(s.groups, type), else: Map.put(s.groups, type, id)

    if Validation.group_type?(type) and Validation.groups?(groups) and
         Validation.group_props?(props) do
      s = Storage.save(%{s | groups: groups})

      if is_nil(id) or is_nil(props) do
        s
      else
        data = %{"$group_type" => type, "$group_id" => id, "$set" => normalize(props)}
        enqueue(s, "$group_set", data, [], time, s.distinct_id)
      end
    else
      invalid(s, "invalid group")
    end
  end

  defp update({:register, props, _}, s) do
    props = Validation.drop_reserved(props, s.logger)

    with :ok <- Validation.track("register", props),
         merged = Map.merge(s.super, normalize(props)),
         :ok <- Validation.track("register", merged) do
      Storage.save(%{s | super: merged})
    else
      {:error, msg} -> invalid(s, msg)
    end
  end

  defp update({:identify, id, time}, s) do
    cond do
      not is_binary(id) or id == "" or not String.valid?(id) ->
        invalid(s, "identify needs a user id")

      id == s.distinct_id ->
        s

      true ->
        enqueue(s, "$identify", %{"$anon_distinct_id" => s.anon}, [], time, id)
    end
  end

  defp update({:increment, {name, by}, time}, s) when is_binary(name) and is_number(by),
    do: update({:track, "$add", %{"$add" => %{name => by}}, [], time}, s)

  defp update({action, props, time}, s)
       when action in [:set_user_properties, :set_once] and is_non_struct_map(props) do
    name = if action == :set_once, do: "$set_once", else: "$set"
    update({:track, name, %{name => props}, [], time}, s)
  end

  defp update({:track, name, props, opts, time}, s) do
    cond do
      Validation.reserved?(name) -> invalid(s, "#{name} is reserved")
      not Keyword.keyword?(opts) -> invalid(s, "invalid options")
      true -> enqueue(s, name, props, opts, time, s.distinct_id)
    end
  end

  defp update({:time, name, _}, s) do
    cond do
      not is_binary(name) or not String.valid?(name) or
          length(String.codepoints(name)) not in 1..255 ->
        invalid(s, "invalid timer name")

      Map.has_key?(s.timers, name) ->
        invalid(s, "timer #{name} restarted")
        put_in(s.timers[name], s.clock.())

      map_size(s.timers) >= 100 ->
        invalid(s, "too many timers")

      true ->
        put_in(s.timers[name], s.clock.())
    end
  catch
    _, _ -> invalid(s, "invalid timer clock")
  end

  defp update({:time_end, name, props, time}, s) do
    case Map.pop(s.timers, name) do
      {nil, _} ->
        invalid(s, "timer #{if is_binary(name), do: name, else: inspect(name)} not running")

      {start, timers} ->
        timing(%{s | timers: timers}, name, start, props, time)
    end
  end

  defp update(_, s), do: invalid(s, "invalid user update")

  defp invalid(s, msg) do
    Duckpanel.warn(s.logger, msg)
    s
  end

  defp normalize(props), do: Map.new(props, fn {k, v} -> {to_string(k), v} end)

  defp session_id(s, time),
    do: if(s.last && time - s.last > 1_800_000, do: Queue.uuid(), else: s.session_id)

  defp mark(props, s, session) do
    if s.marked == session, do: props, else: Map.put(props, "$session_start", true)
  end

  defp put_groups(props, groups) when map_size(groups) == 0, do: props
  defp put_groups(props, groups), do: Map.put(props, "$groups", groups)

  defp enqueue(s, name, props, opts, time, id) do
    props = Validation.drop_reserved(props, s.logger)

    session = session_id(s, time)

    with :ok <- Validation.track(name, props),
         merged =
           s.super
           |> Map.merge(s.auto)
           |> Map.merge(if s.screen, do: %{"$screen_name" => s.screen}, else: %{})
           |> Map.put("$session_id", session)
           |> put_groups(s.groups)
           |> Map.merge(normalize(props))
           |> mark(s, session),
         :ok <- Validation.track(name, merged) do
      days = lifetime(s, name, opts, time)
      event = Wire.event(name, time, id, merged, days)
      crumb = %{"kind" => "event", "message" => name, "t" => time}
      with_data = Map.put(crumb, "data", props)
      crumb = if byte_size(Wire.encode(with_data)) <= 2048, do: with_data, else: crumb

      append_event(
        %{s | trail: Enum.take(s.trail ++ [crumb], -100), distinct_id: id},
        event,
        session,
        time
      )
    else
      {:error, msg} -> invalid(s, msg)
    end
  end

  defp timing(s, name, start, props, time) do
    session = session_id(s, time)

    auto =
      s.auto
      |> Map.take(~w($platform $os $os_version $app_version $release $update_id $environment))
      |> Map.put("$session_id", session)
      |> mark(s, session)

    with ms when is_integer(ms) <- Timing.duration_ms(start, s.clock.()),
         {:ok, merged} <- Timing.properties(auto, props, name, ms) do
      event = Wire.event("$timing", time, s.distinct_id, merged, lifetime(s, "$timing", [], time))
      append_event(s, event, session, time)
    else
      nil -> invalid(s, "invalid timer duration")
      {:error, msg} -> invalid(s, msg)
    end
  catch
    _, _ -> invalid(s, "invalid timing")
  end

  defp append_event(s, event, session, time) do
    %{s | session_id: session, marked: session, last: time}
    |> Queue.push(event)
    |> Storage.append(event)
    |> pump()
  end

  defp capture(s, error, stack, context, time, handled \\ true) do
    session = session_id(s, time)

    auto = s.auto |> put_groups(s.groups) |> mark(s, session)
    report = Map.put(%{s | auto: auto}, :handled, handled)

    case Duckpanel.Report.prepare(report, error, stack, context, session) do
      {:drop, limits} ->
        %{s | limits: limits}

      {:send, props, limits} ->
        event = Wire.event("$error", time, s.distinct_id, props, lifetime(s, "$error", [], time))

        %{s | limits: limits, last: time, session_id: session, marked: session}
        |> Queue.push(event)
        |> Storage.save()
        |> pump()
    end
  catch
    _, _ -> invalid(s, "invalid error report or before_send callback")
  end

  defp screen(s, name, time) do
    if is_binary(name) and name != "" and String.valid?(name) do
      {prefix, rest} = Enum.split(String.codepoints(name), 200)
      if rest != [], do: Duckpanel.warn(s.logger, "screen name cut to 200 characters")
      s = %{s | screen: IO.iodata_to_binary(prefix)}
      crumb = %{"kind" => "screen", "message" => s.screen, "t" => time}
      if s.out, do: s, else: %{s | trail: Enum.take(s.trail ++ [crumb], -100)}
    else
      invalid(s, "screen name required")
    end
  end

  # Retain the monitor only. A late completion cannot match any discarded batch.
  defp discard(s), do: %{s | events: [], batches: [], dropped: 0, trail: [], timers: %{}}

  @impl true
  def handle_call({:submit, {:screen, name, time}}, _, s),
    do: {:reply, :ok, screen(s, name, time)}

  def handle_call({:submit, _}, _, %{out: true} = s), do: {:reply, :ok, s}
  def handle_call({:submit, message}, _, s), do: {:reply, :ok, update(message, s)}

  def handle_call({:capture, _, _, _, _}, _, %{out: true} = s), do: {:reply, :ok, s}

  def handle_call({:capture, error, stack, context, time}, _, s),
    do: {:reply, :ok, capture(s, error, stack, context, time)}

  def handle_call(:opted_out?, _, s), do: {:reply, s.out, s}
  def handle_call(:distinct_id, _, s), do: {:reply, s.distinct_id, s}

  def handle_call(:reset, _, s) do
    id = Queue.uuid()

    {:reply, :ok,
     Storage.save(%{
       s
       | anon: id,
         distinct_id: id,
         session_id: Queue.uuid(),
         last: nil,
         groups: %{},
         super: %{},
         trail: []
     })}
  end

  def handle_call(:opt_out, _, s),
    do: {:reply, :ok, Storage.save(discard(%{s | out: true, choice: true}))}

  def handle_call(:opt_in, _, s),
    do: {:reply, :ok, Storage.save(%{s | out: false, choice: false, trail: []})}

  def handle_call(:flush, _, %{out: true} = s), do: {:reply, :ok, s}

  def handle_call(:flush, from, s) do
    {:noreply, flush(%{s | waiters: [from | s.waiters]})}
  end

  defp flush(s), do: s |> Queue.build() |> Storage.save() |> pump()
  @impl true
  def handle_info({:crash, error, stack}, %{out: false} = s),
    do: {:noreply, capture(s, error, stack, %{}, System.system_time(:millisecond), false)}

  def handle_info({:timeout, ref, :save}, %{save_timer: ref} = s),
    do: {:noreply, Storage.save(s)}

  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.flush_interval)
    {:noreply, flush(s)}
  end

  def handle_info({:retry, id}, s) do
    {:noreply, retry(s, id)}
  end

  def handle_info({:DOWN, ref, :process, _, result}, %{flight: {ref, id}} = s),
    do: {:noreply, finish(s, id, result)}

  def handle_info(_, s), do: {:noreply, s}

  defp finish(s, id, result), do: s |> complete_request(id, result) |> Storage.save() |> pump()
  @impl true
  def terminate(_, s), do: s |> flush() |> drain()
  # During shutdown only consume request completions. Retries resume on restart.
  defp drain(%{flight: nil}), do: :ok

  defp drain(%{flight: {ref, id}} = s) do
    receive do
      {:DOWN, ^ref, :process, _, result} -> s |> finish(id, result) |> drain()
    end
  end
end
