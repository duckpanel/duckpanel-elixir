defmodule Duckpanel.ServerClient do
  @moduledoc "Supervised, memory-only analytics client for many users."
  use GenServer
  alias Duckpanel.{CrashHook, Delivery, Queue, Report, Timing, Validation, Wire}
  defstruct [:server, :id, :props]

  defmodule Timer do
    @moduledoc false
    defstruct [:server, :id, :name, :start, :done, :logger]
  end

  @excluded ~w($session_id $os $os_version $locale $screen $device $device_id $device_model $manufacturer $browser $browser_version $screen_width $screen_height)

  def child_spec(opts),
    do: %{
      id: opts[:name] || __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: 61_000
    }

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name])) do
      {:error, {:already_started, _}} = result ->
        Duckpanel.warn(opts[:logger], "already initialized")
        result

      result ->
        result
    end
  end

  def context(server, id, props \\ %{}), do: %__MODULE__{server: server, id: id, props: props}

  def time(%__MODULE__{} = c, name), do: time(c, c.id, name)

  def time(server, id, name) do
    case call(server, {:time, id, name}) do
      %Timer{} = timer -> timer
      _ -> %Timer{}
    end
  rescue
    _ ->
      Duckpanel.warn(nil, "missing server client")
      %Timer{}
  end

  def time_end(timer, props \\ %{})
  def time_end(%Timer{done: nil}, _), do: :ok

  def time_end(%Timer{} = timer, props) do
    case :atomics.compare_exchange(timer.done, 1, 0, 1) do
      :ok -> call(timer.server, {:time_end, timer, props})
      _ -> Duckpanel.warn(timer.logger, "timer already ended")
    end
  rescue
    _ -> Duckpanel.warn(timer.logger, "invalid timer")
  end

  def time_end(_, _), do: Duckpanel.warn(nil, "invalid timer")

  @doc "Sets account properties for a distinct ID without remembering the account."
  def group(c, id, type, group_id, props), do: submit(c, id, {:group, type, group_id, props})

  def track(c, event), do: track(c, bound(c), event, %{}, [])

  def track(%__MODULE__{} = c, event, props) when is_map(props),
    do: track(c, c.id, event, props, [])

  def track(c, id, event), do: track(c, id, event, %{}, [])

  def track(%__MODULE__{} = c, event, props, opts) when is_map(props) and is_list(opts),
    do: track(c, c.id, event, props, opts)

  def track(c, id, event, props), do: track(c, id, event, props, [])
  def track(c, id, event, props, opts), do: submit(c, id, {:event, event, props, opts})

  for {fun, name} <- [set_user_properties: "$set", set_once: "$set_once"] do
    def unquote(fun)(c, props), do: unquote(fun)(c, bound(c), props)

    def unquote(fun)(c, id, props) when is_non_struct_map(props),
      do: track(c, id, unquote(name), %{unquote(name) => props})

    def unquote(fun)(c, id, _), do: submit(c, id, :invalid)
  end

  def increment(c, name), do: increment(c, bound(c), name, 1)
  def increment(%__MODULE__{} = c, name, n) when is_number(n), do: increment(c, c.id, name, n)
  def increment(c, id, name), do: increment(c, id, name, 1)

  def increment(c, id, name, n) when is_binary(name) and is_number(n),
    do: track(c, id, "$add", %{"$add" => %{name => n}})

  def increment(c, id, _, _), do: submit(c, id, :invalid)

  def capture_error(c, error, opts \\ []) do
    {:current_stacktrace, [_ | frames]} = Process.info(self(), :current_stacktrace)
    id = Keyword.get(opts, :distinct_id, bound(c, "$server"))

    submit(
      c,
      id,
      {:error, error, opts[:stacktrace] || frames, Keyword.get(opts, :context, %{}), true}
    )
  rescue
    _ -> Duckpanel.warn(nil, "invalid error options")
  end

  defp bound(c, default \\ nil)
  defp bound(%__MODULE__{id: id}, _), do: id
  defp bound(_, default), do: default

  defp submit(%__MODULE__{server: server, props: props}, id, msg),
    do: call(server, {id, props, msg})

  defp submit(server, id, msg), do: call(server, {id, %{}, msg})
  def flush(c), do: call(c, :flush)
  def shutdown(c), do: call(c, :shutdown)
  defp call(%__MODULE__{server: s}, msg), do: call(s, msg)

  defp call(server, msg) do
    GenServer.call(server, msg, :infinity)
  catch
    :exit, _ -> Duckpanel.warn(nil, "missing server client")
  end

  @impl true
  def init(o) do
    case Duckpanel.Endpoint.resolve(o[:endpoint], o[:logger]) do
      nil -> :ignore
      endpoint -> initialize(o, endpoint)
    end
  end

  defp initialize(o, endpoint) do
    Process.flag(:trap_exit, true)
    key = Keyword.fetch!(o, :key)
    true = is_binary(key) and key != "" and String.valid?(key)
    scheme = URI.new!(endpoint).scheme
    # OTP stops lazy code loading before application termination. A first
    # request during SIGTERM still needs the encoder, UUID and HTTP stack.
    apps = if scheme == "https", do: [:inets, :ssl, :public_key, :asn1], else: [:inets]
    modules = Enum.flat_map(apps, &Application.spec(&1, :modules))

    Code.ensure_all_loaded!([
      :crypto,
      :ssl,
      :json,
      Queue,
      Wire,
      Duckpanel.Transport,
      Duckpanel | modules
    ])

    :httpc.ssl_verify_host_options(true)
    interval = Delivery.clamp(o, :flush_interval, 10_000, 1000, 600_000)
    defaults = Validation.drop_reserved(Keyword.get(o, :default_props, %{}), o[:logger])
    :ok = Validation.track("defaults", defaults)
    timeout = Keyword.get(o, :request_timeout, 30_000)
    true = is_integer(timeout) and timeout > 0

    s = %{
      logger: o[:logger],
      clock: Timing.clock(o),
      url: String.to_charlist(endpoint <> Wire.path(key)),
      request_timeout: timeout,
      flush_interval: interval,
      timer: Process.send_after(self(), :tick, interval),
      flush_at: Delivery.clamp(o, :flush_at, 50, 1, 500),
      max_queued_events: Delivery.clamp(o, :max_queued_events, 10_000, 100, 100_000),
      timeout: Delivery.clamp(o, :shutdown_timeout_ms, 5000, 0, 60_000),
      auto:
        %{
          "$platform" => "server",
          "$runtime" => "elixir",
          "$runtime_version" => System.version()
        }
        |> Map.merge(Duckpanel.Metadata.release(o)),
      super: normalize(defaults),
      error_opts:
        Keyword.take(o, [
          :capture_errors,
          :before_send,
          :environment,
          :release,
          :debug_id,
          :update_id
        ]),
      limits: %{},
      trail: [],
      ttl: Delivery.ttl(o, now(), nil, o[:logger]),
      flight: nil,
      events: [],
      batches: [],
      dropped: 0,
      waiters: [],
      closed: false
    }

    if o[:capture_errors] == true, do: {:ok, s, {:continue, :subscribe}}, else: {:ok, s}
  end

  @impl true
  def handle_continue(:subscribe, s) do
    CrashHook.subscribe()
    {:noreply, s}
  end

  defp now, do: System.system_time(:millisecond)
  defp normalize(props), do: Map.new(props, fn {k, v} -> {to_string(k), v} end)
  @impl true
  def handle_call(_, _, %{closed: true} = s),
    do: {:reply, Duckpanel.warn(s.logger, "server client shut down"), s}

  def handle_call(:shutdown, _, s), do: {:reply, :ok, close(s)}

  def handle_call(:flush, from, s),
    do: {:noreply, flush_pending(%{s | waiters: [from | s.waiters]})}

  def handle_call({:time, id, name}, _, s) do
    timer =
      cond do
        not valid_id?(id) ->
          Duckpanel.warn(s.logger, "invalid distinct_id")

        not is_binary(name) or not String.valid?(name) or
            length(String.codepoints(name)) not in 1..255 ->
          Duckpanel.warn(s.logger, "invalid timer name")

        true ->
          %Timer{
            server: self(),
            id: id,
            name: name,
            start: s.clock.(),
            done: :atomics.new(1, []),
            logger: s.logger
          }
      end

    {:reply, timer, s}
  catch
    _, _ -> {:reply, Duckpanel.warn(s.logger, "invalid timer clock"), s}
  end

  def handle_call({:time_end, timer, props}, _, s), do: {:reply, :ok, timing(s, timer, props)}

  def handle_call({id, scope, msg}, _, s), do: {:reply, :ok, record(s, id, scope, msg)}

  defp valid_id?(id), do: is_binary(id) and id != "" and String.valid?(id)

  defp timing(s, timer, props) do
    with ms when is_integer(ms) <- Timing.duration_ms(timer.start, s.clock.()),
         {:ok, merged} <- Timing.properties(s.auto, props, timer.name, ms) do
      {:ok, next} = enqueue(s, timer.id, "$timing", merged, [], now())
      next
    else
      nil -> warn(s, "invalid timer duration")
      {:error, reason} -> warn(s, reason)
    end
  catch
    _, _ -> warn(s, "invalid timing")
  end

  defp record(s, id, scope, msg) do
    with true <- valid_id?(id),
         scope = Validation.drop_reserved(scope, s.logger),
         :ok <- Validation.track("context", scope),
         base = s.super |> Map.merge(s.auto) |> Map.merge(normalize(scope)) |> Map.drop(@excluded),
         {:ok, next} <- prepare(s, id, base, msg) do
      next
    else
      false -> warn(s, "invalid distinct_id")
      {:error, reason} -> warn(s, reason)
    end
  catch
    _, _ -> warn(s, "invalid event or error callback")
  end

  defp warn(s, msg) do
    Duckpanel.warn(s.logger, msg)
    s
  end

  defp put_groups(props, nil, _), do: props

  defp put_groups(props, groups, s) do
    cond do
      not Validation.groups?(groups) ->
        warn(s, "invalid groups")
        props

      map_size(groups) == 0 ->
        props

      true ->
        Map.put(props, "$groups", normalize(groups))
    end
  end

  defp prepare(s, id, base, {:group, type, group_id, props}) do
    cond do
      not Validation.group_type?(type) or not Validation.group_id?(group_id) or
          not Validation.group_props?(props) ->
        {:error, "invalid group"}

      is_nil(props) ->
        {:ok, s}

      true ->
        merged =
          Map.merge(base, %{
            "$group_type" => type,
            "$group_id" => group_id,
            "$set" => normalize(props)
          })

        with :ok <- Validation.track("$group_set", merged),
             do: enqueue(s, id, "$group_set", merged, [], now())
    end
  end

  defp prepare(s, id, base, {:event, name, props, opts}) do
    with false <- Validation.reserved?(name),
         props = Validation.drop_reserved(props, s.logger),
         :ok <- Validation.track(name, props),
         merged = Map.drop(Map.merge(base, normalize(props)), @excluded),
         true <- Keyword.keyword?(opts) and is_integer(Keyword.get(opts, :time, 0)),
         merged = put_groups(merged, Keyword.get(opts, :groups), s),
         :ok <- Validation.track(name, merged) do
      enqueue(s, id, name, merged, opts, Keyword.get(opts, :time, now()))
    else
      true -> {:error, "#{name} is reserved"}
      false -> {:error, "invalid options"}
      error -> error
    end
  end

  defp prepare(s, id, base, {:error, error, stack, data, handled}) do
    scoped =
      Map.merge(s, %{
        super: base,
        auto: Map.take(base, Map.keys(s.auto)),
        handled: handled,
        # A crashed process leaves the VM running.
        fatal: false
      })

    case Report.prepare(scoped, error, stack, data, nil) do
      {:drop, limits} ->
        {:ok, %{s | limits: limits}}

      {:send, props, limits} ->
        enqueue(
          %{s | limits: limits},
          id,
          "$error",
          Map.put(Map.drop(props, @excluded), "$trail", []),
          [],
          now()
        )
    end
  end

  defp prepare(_, _, _, _), do: {:error, "invalid user update"}

  defp enqueue(s, id, name, props, opts, time) do
    event = Wire.event(name, time, id, props, Delivery.lifetime(s, name, opts, time))
    {:ok, s |> Queue.push(event) |> Delivery.pump()}
  end

  @impl true
  def handle_info(_, %{closed: true} = s), do: {:noreply, s}

  def handle_info(:tick, s),
    do:
      {:noreply, flush_pending(%{s | timer: Process.send_after(self(), :tick, s.flush_interval)})}

  def handle_info({:retry, id}, s), do: {:noreply, Delivery.retry(s, id)}

  def handle_info({:DOWN, ref, :process, _, result}, %{flight: {ref, id}} = s),
    do: {:noreply, finish(s, id, result)}

  def handle_info({:crash, error, stack}, s),
    do: {:noreply, record(s, "$server", %{}, {:error, error, stack, %{}, false})}

  def handle_info(_, s), do: {:noreply, s}

  defp finish(s, id, result),
    do: s |> Delivery.complete_request(id, result, :memory) |> Delivery.pump()

  defp flush_pending(s), do: s |> Queue.build() |> Delivery.pump()

  @impl true
  def terminate(_, s), do: close(s)
  defp close(%{closed: true} = s), do: s

  defp close(s) do
    deadline = System.monotonic_time(:millisecond) + s.timeout
    Process.cancel_timer(s.timer)
    if s.error_opts[:capture_errors] == true, do: CrashHook.unsubscribe()
    s |> flush_pending() |> drain(deadline)
  end

  defp drain(%{batches: [], flight: nil} = s, _), do: %{s | closed: true}

  defp drain(s, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:DOWN, ref, :process, _, result} when ref == elem(s.flight, 0) ->
        drain(finish(s, elem(s.flight, 1), result), deadline)

      {:retry, id} ->
        drain(Delivery.retry(s, id), deadline)
    after
      remaining ->
        if s.flight, do: Process.exit(s.worker, :kill)

        Enum.each(s.batches, fn b ->
          if b[:retry_timer], do: Process.cancel_timer(b.retry_timer)
        end)

        count = Enum.reduce(s.batches, 0, &(&1.count + &2))
        Duckpanel.warn(s.logger, "#{count} undelivered events")
        Enum.each(s.waiters, &GenServer.reply(&1, :ok))
        %{s | closed: true, batches: [], flight: nil, waiters: []}
    end
  end
end
