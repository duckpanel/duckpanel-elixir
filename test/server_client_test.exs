defmodule Duckpanel.ServerClientTest do
  use ExUnit.Case
  alias Duckpanel.ServerClient, as: S

  setup do
    owner = self()
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])
    {:ok, p} = :inet.port(l)

    opts = [
      key: "abc",
      endpoint: "http://127.0.0.1:#{p}",
      logger: &send(owner, &1),
      shutdown_timeout_ms: 0
    ]

    %{opts: opts, listener: l}
  end

  defp events(s), do: :sys.get_state(s).events

  test "groups count toward the event property limit", %{opts: o} do
    c = start_supervised!({S, o})
    count = 255 - map_size(:sys.get_state(c).auto)
    props = Map.new(1..count, &{"p#{&1}", 1})
    S.track(c, "u", "full", props, groups: %{"company" => "acme"})
    assert_receive "duckpanel: more than 255 properties"
    assert events(c) == []
  end

  test "release fields on events and timings", %{opts: o} do
    c =
      start_supervised!(
        {S,
         [
           release: "r1",
           update_id: "u1",
           environment: "staging",
           default_props: %{"$release" => "default"}
         ] ++ o}
      )

    S.track(c, "u", "opened")
    S.time_end(S.time(c, "u", "job"))
    assert [%{"event" => "opened"}, %{"event" => "$timing"}] = events(c)

    for event <- events(c) do
      assert %{"$release" => "r1", "$update_id" => "u1", "$environment" => "staging"} =
               event["props"]
    end

    ctx = S.context(c, "u", %{"$release" => "context"})
    S.track(ctx, "scoped")
    assert List.last(events(c))["props"]["$release"] == "context"
    S.track(c, "u", "custom", %{"$release" => "caller"})
    assert List.last(events(c))["props"]["$release"] == "caller"
  end

  test "production environment appears only on errors and release has no default", %{opts: o} do
    c = start_supervised!({S, o})
    S.track(c, "u", "opened")
    S.capture_error(c, RuntimeError.exception("x"))
    assert [%{"props" => props}, %{"event" => "$error", "props" => error}] = events(c)
    refute Map.has_key?(props, "$release")
    refute Map.has_key?(props, "$environment")
    assert error["$environment"] == "production"
  end

  test "defaults and context drop reserved properties", %{opts: o} do
    s = start_supervised!({S, [default_props: %{"$groups" => "x"}] ++ o})
    assert_receive "duckpanel: $groups is reserved, dropped"
    S.track(S.context(s, "u", %{"$groups" => "y"}), "opened")
    assert_receive "duckpanel: $groups is reserved, dropped"
    assert [%{"props" => props}] = events(s)
    refute Map.has_key?(props, "$groups")
  end

  test "track drops reserved properties", %{opts: o} do
    s = start_supervised!({S, o})
    S.track(s, "u", "opened", %{"$session_start" => "x", :"$groups" => "y", "$utm_source" => "z"})
    assert [%{"event" => "opened", "props" => props}] = events(s)

    for key <- ~w($session_start $groups $utm_source) do
      warning = "duckpanel: #{key} is reserved, dropped"
      assert_receive ^warning
      refute Map.has_key?(props, key)
    end
  end

  test "default timer clock never decreases", %{opts: o} do
    s = start_supervised!({S, o})
    first = S.time(s, "u", "job").start
    assert is_number(first)
    assert S.time(s, "u", "job").start >= first
  end

  describe "timers" do
    setup %{opts: o} do
      clock = start_supervised!({Agent, fn -> 0 end})

      s =
        start_supervised!(
          {S, [clock: fn -> Agent.get(clock, & &1) end, default_props: %{default: 1}] ++ o}
        )

      %{s: s, clock: clock}
    end

    test "send only automatic and caller props once", %{s: s, clock: clock} do
      t = S.time(s, "u-9", "job")
      Agent.update(clock, fn _ -> 40 end)
      S.time_end(t, %{ok: true})
      S.time_end(t)
      assert_received "duckpanel: timer already ended"
      assert [%{"event" => "$timing", "distinct_id" => "u-9", "props" => props}] = events(s)

      assert props == %{
               "$platform" => "server",
               "$runtime" => "elixir",
               "$runtime_version" => System.version(),
               "ok" => true,
               "$name" => "job",
               "$duration_ms" => 40
             }
    end

    test "use bound or explicit IDs without context props", %{s: s} do
      c = S.context(s, "bound", %{ctx: 1})
      S.time_end(S.time(c, "job"))
      S.time_end(S.time(c, "other", "$error"))
      assert Enum.map(events(s), & &1["distinct_id"]) == ~w(bound other)
      for e <- events(s), do: refute(Map.has_key?(e["props"], "ctx"))
    end

    test "concurrent ends send once", %{s: s} do
      t = S.time(s, "u", "job")
      Task.await_many(for _ <- 1..2, do: Task.async(fn -> S.time_end(t) end))
      assert_received "duckpanel: timer already ended"
      assert [_] = events(s)
    end

    test "bad props consume the handle", %{s: s} do
      for props <- [%{"$x" => 1}, %{"$x": 1}, %{x: String.duplicate("a", 8193)}, [], %URI{}] do
        t = S.time(s, "u", "job")
        S.time_end(t, props)
        assert_received "duckpanel: " <> _
        S.time_end(t)
        assert_received "duckpanel: timer already ended"
        refute_received "duckpanel: " <> _
      end

      assert events(s) == []
    end

    test "round half up and accept exactly one day", %{s: s, clock: clock} do
      for ms <- [1.4, 2.5, 86_400_000, 86_400_001, -1] do
        Agent.update(clock, fn _ -> 0 end)
        t = S.time(s, "u", "job")
        Agent.update(clock, fn _ -> ms end)
        S.time_end(t)
        if ms < 0 or ms > 86_400_000, do: assert_received("duckpanel: " <> _)
        refute_received "duckpanel: " <> _
      end

      assert Enum.map(events(s), & &1["props"]["$duration_ms"]) == [1, 3, 86_400_000]
    end

    test "refused starts warn once and return inert timers", %{s: s} do
      for id <- ["", 4, nil, <<255>>], do: refused(S.time(s, id, "job"))
      for name <- ["", String.duplicate("a", 256), <<255>>], do: refused(S.time(s, "u", name))
      assert events(s) == []
      t = S.time(s, "u", "job")
      S.shutdown(s)
      S.time_end(t)
      assert_received "duckpanel: server client shut down"
      refused(S.time(s, "u", "job"))

      assert ExUnit.CaptureIO.capture_io(:stderr, fn ->
               inert(S.time(:missing_server, "u", "job"))
             end) == "duckpanel: missing server client\n"
    end
  end

  defp refused(t) do
    assert_received "duckpanel: " <> _
    inert(t)
    refute_received "duckpanel: " <> _
  end

  defp inert(t) do
    assert %{__struct__: S.Timer, done: nil} = t
    assert :ok = S.time_end(t)
  end

  test "server and context reject reserved events once per call", %{opts: o} do
    s = start_supervised!({S, o})
    c = S.context(s, "a")

    names =
      ~w($timing $error $app_start $screen_load $web_vitals $hang $frame_stats $network_stats $group_set)

    for name <- names do
      warning = "duckpanel: #{name} is reserved"
      S.track(s, "a", name)
      assert_received ^warning
      refute_received "duckpanel: " <> _
      S.track(c, name)
      assert_received ^warning
      refute_received "duckpanel: " <> _
    end

    assert events(s) == []
    S.track(s, "a", "buy")
    S.set_user_properties(c, %{x: 1})
    S.set_once(c, %{x: 1})
    S.increment(c, "n", 2)
    assert Enum.map(events(s), & &1["event"]) == ~w(buy $set $set_once $add)
  end

  test "isolated contexts and merge order", %{opts: o} do
    s = start_supervised!({S, [{:default_props, %{"$runtime" => "bad", x: 0, y: 0}} | o]})

    1..40
    |> Task.async_stream(fn i ->
      c = S.context(s, to_string(i), %{x: i, y: i})
      S.track(c, "buy", %{y: 99}, time: 42)
    end)
    |> Stream.run()

    assert length(events(s)) == 40

    for event <- events(s) do
      assert %{"distinct_id" => id, "props" => p, "time" => 42} = event

      assert p == %{
               "$platform" => "server",
               "$runtime" => "elixir",
               "$runtime_version" => System.version(),
               "x" => String.to_integer(id),
               "y" => 99
             }
    end

    c = S.context(s, "a")
    S.set_user_properties(c, %{x: 1})
    S.set_once(c, "b", %{x: 1})
    S.increment(c, "n", 2)

    assert Enum.map(Enum.drop(events(s), 40), &{&1["event"], &1["distinct_id"]}) == [
             {"$set", "a"},
             {"$set_once", "b"},
             {"$add", "a"}
           ]
  end

  test "invalid IDs and merged overflow warn once", %{opts: o} do
    s = start_supervised!({S, o})
    S.track(s, "missing")
    S.increment(s, nil, "n")
    S.set_once(s, "", %{})
    S.set_user_properties(s, 1, %{})
    S.capture_error(s, RuntimeError.exception("x"), distinct_id: nil)

    for _ <- 1..5 do
      assert_receive "duckpanel: " <> msg
      assert msg =~ "distinct_id"
    end

    S.track(s, "a", "big", Map.new(1..253, &{to_string(&1), 1}))
    assert_receive "duckpanel: " <> _
    refute_received _
    assert events(s) == []
  end

  defp assert_error_ids(events) do
    assert Enum.map(events, &{&1["props"]["$error_message"], &1["distinct_id"]}) == [
             {"bound", "x"},
             {"override", "y"},
             {"anonymous", "$server"}
           ]
  end

  test "capture_error distinct_id precedence", %{opts: o} do
    s = start_supervised!({S, o})
    c = S.context(s, "x")
    S.capture_error(c, RuntimeError.exception("bound"))
    S.capture_error(c, RuntimeError.exception("override"), distinct_id: "y")
    S.capture_error(s, RuntimeError.exception("anonymous"))
    refute_received "duckpanel: " <> _

    for id <- [nil, "", 42] do
      S.capture_error(c, RuntimeError.exception("invalid #{inspect(id)}"), distinct_id: id)
      assert_received "duckpanel: invalid distinct_id"
      refute_received "duckpanel: " <> _
    end

    assert_error_ids(events(s))
  end

  defp adapter_line(port) do
    assert_receive {^port, {:data, {:eol, line}}}, 5000
    :json.decode(line)
  end

  defp command(port, cmd, args, warnings \\ []) do
    request = Map.merge(args, %{cmd: cmd, id: cmd})
    Port.command(port, [:json.encode(request), "\n"])
    for warning <- warnings, do: assert(%{"warning" => ^warning} = adapter_line(port))
    assert %{"id" => ^cmd, "ok" => true, "value" => value} = adapter_line(port)
    value
  end

  test "server adapter capture_error distinct_id precedence", %{opts: o, listener: l} do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        line: 4096,
        args: [
          "-pa",
          Application.app_dir(:duckpanel, "ebin"),
          "-e",
          ~s|Application.ensure_all_started(:duckpanel); Code.require_file("conformance/server_adapter.exs")|
        ]
      ])

    try do
      assert %{"hello" => _} = adapter_line(port)
      command(port, "init", %{key: "abc", options: %{endpoint: o[:endpoint]}})
      handle = command(port, "context", %{distinct_id: "x"})
      command(port, "capture_error", %{context: handle, message: "bound"})
      command(port, "capture_error", %{context: handle, message: "override", distinct_id: "y"})

      command(port, "capture_error", %{context: handle, message: "invalid", distinct_id: :null}, [
        "duckpanel: invalid distinct_id"
      ])

      command(port, "capture_error", %{message: "anonymous"})
      body = Task.async(fn -> serve(l) end)
      command(port, "flush", %{})
      assert_error_ids(:json.decode(Task.await(body))["events"])
      command(port, "close", %{})
      assert_receive {^port, {:exit_status, 0}}, 5000
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defmodule FailingServer do
    @moduledoc false
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def init(opts) do
      if opts == :trap, do: Process.flag(:trap_exit, true)
      {:ok, nil}
    end

    @impl true
    def handle_cast({:stop, reason}, state), do: {:stop, reason, state}
    def handle_cast(:fail, _), do: raise("server failure")
  end

  test "manual reports include the exception mechanism and source line", %{opts: o} do
    owner = self()
    s = start_supervised!({S, [before_send: &send(owner, &1)] ++ o})
    line = __ENV__.line + 1
    stack = [{__MODULE__, :example, 0, [file: __ENV__.file, line: line]}]
    S.capture_error(s, RuntimeError.exception("manual"), stacktrace: stack)
    assert_receive report
    assert report["$mechanism"] == "exception"
    assert report["$fatal"] == false
    frame = Enum.find(report["$frames"], & &1["in_app"])
    assert frame["line"] == line
    refute Map.has_key?(frame, "column")
  end

  test "BIF frames omit unknown positions", %{opts: o} do
    owner = self()
    s = start_supervised!({S, [before_send: &send(owner, &1)] ++ o})

    try do
      String.to_integer("x")
    rescue
      error in ArgumentError -> S.capture_error(s, error, stacktrace: __STACKTRACE__)
    end

    assert_receive %{"$frames" => [frame | _]}
    refute Map.has_key?(frame, "line")
    refute Map.has_key?(frame, "column")
  end

  defmodule LogHandler do
    @moduledoc false
    def log(event, %{config: owner}), do: send(owner, {:logged, event})
  end

  defp assert_exit(pid, reason, stop) do
    ref = Process.monitor(pid)
    stop.()
    assert_receive {:DOWN, ^ref, :process, ^pid, ^reason}, 2000
  end

  @tag capture_log: true
  test "requested exits leave crash capture and existing log handlers alone", %{opts: o} do
    owner = self()
    :ok = :logger.add_handler(LogHandler, LogHandler, %{config: owner})
    on_exit(fn -> :logger.remove_handler(LogHandler) end)

    before_send = fn report ->
      send(owner, {:report, report})
      report
    end

    client = start_supervised!({S, [capture_errors: true, before_send: before_send] ++ o})
    # Wait for the subscription in handle_continue.
    assert events(client) == []
    hook = Process.whereis(Duckpanel.CrashHook)

    for reason <- [:normal, :shutdown, {:shutdown, :done}] do
      run = fn ->
        receive do
          :stop -> exit(reason)
        end
      end

      pid = spawn(run)
      assert_exit(pid, reason, fn -> send(pid, :stop) end)
      {:ok, task} = Task.start(run)
      assert_exit(task, reason, fn -> send(task, :stop) end)
      {:ok, server} = GenServer.start(FailingServer, nil)
      assert_exit(server, reason, fn -> GenServer.cast(server, {:stop, reason}) end)

      # OTP normally suppresses these reports. Also exercise the filter if one arrives.
      event = %{
        msg: {:report, %{label: {:proc_lib, :crash}, report: [[error_info: {:exit, reason, []}]]}}
      }

      assert :ignore = Duckpanel.CrashHook.filter(event, hook)
    end

    {:ok, server} = GenServer.start(FailingServer, nil)
    assert_exit(server, :shutdown, fn -> GenServer.stop(server, :shutdown) end)

    for {shutdown, reason} <- [{5000, :shutdown}, {:brutal_kill, :killed}] do
      child = Supervisor.child_spec({FailingServer, :trap}, shutdown: shutdown)
      {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)
      [{_, pid, _, _}] = Supervisor.which_children(sup)
      assert_exit(pid, reason, fn -> :ok = Supervisor.terminate_child(sup, child.id) end)
      Supervisor.stop(sup)
    end

    refute_receive {:report, _}
    {pid, ref} = spawn_monitor(fn -> raise "still live" end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _}}
    assert_receive {:report, %{"$error_message" => "still live"}}, 2000
    assert_receive {:logged, %{msg: {_, [^pid, {%RuntimeError{message: "still live"}, _}]}}}, 2000
  end

  @tag capture_log: true
  test "anonymous errors and opt-in crash capture", %{opts: o} do
    owner = self()

    s =
      start_supervised!(
        {S,
         [
           {:capture_errors, true},
           {:before_send,
            fn report ->
              send(owner, report)
              report
            end}
           | o
         ]}
      )

    S.capture_error(s, RuntimeError.exception("manual"))
    assert_receive %{"$handled" => true}
    {pid, ref} = spawn_monitor(fn -> raise "automatic" end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _}}
    assert_receive %{"$handled" => false, "$error_message" => "automatic"} = report, 2000
    assert report["$mechanism"] == "exception"
    assert report["$fatal"] == false
    Task.start(fn -> raise "task failure" end)
    assert_receive %{"$handled" => false, "$error_message" => "task failure"}, 2000
    {:ok, pid} = GenServer.start(FailingServer, nil)
    GenServer.cast(pid, :fail)
    assert_receive %{"$error_message" => "server failure"}, 2000
    refute_receive %{"$error_message" => "server failure"}
    assert Enum.map(events(s), & &1["distinct_id"]) == List.duplicate("$server", 4)
  end

  test "error call sites, hook and limiter", %{opts: o} do
    s = start_supervised!({S, [{:before_send, &Map.put(&1, "edited", true)} | o]})
    c = S.context(s, "x", %{team: 1})
    e = RuntimeError.exception("oops")
    for _ <- 1..7, do: S.capture_error(c, e)
    S.capture_error(c, e, distinct_id: "y", context: %{a: 1})
    assert length(events(s)) == 6
    assert %{"distinct_id" => "y", "props" => p} = List.last(events(s))

    assert %{
             "team" => 1,
             "edited" => true,
             "$trail" => [],
             "$environment" => "production",
             "$context" => %{a: 1}
           } = p

    refute Map.has_key?(p, "$session_id")
    assert hd(p["$frames"])["line"] != hd(hd(events(s))["props"]["$frames"])["line"]
  end

  test "oldest events are evicted and drops reported once on shutdown", %{opts: o, listener: l} do
    s =
      start_supervised!(
        {S, Keyword.merge(o, flush_at: 200, max_queued_events: 100, shutdown_timeout_ms: 3000)}
      )

    for i <- 1..105,
        do: S.track(s, to_string(i), "import", %{"$os" => "ignored"}, time: 123, ttl: %{days: 2})

    body = Task.async(fn -> serve(l) end)
    S.shutdown(s)
    assert %{"sdk" => %{"dropped" => 5}, "events" => events} = :json.decode(Task.await(body))
    assert length(events) == 100
    assert %{"distinct_id" => "6", "ttl_days" => 2} = hd(events)
    refute Map.has_key?(hd(events)["props"], "$os")
    refute_received "duckpanel: " <> _
  end

  test "shutdown bounds in-flight delivery and ignores later calls", %{opts: o} do
    s = start_supervised!({S, Keyword.merge(o, shutdown_timeout_ms: -1, flush_at: 1)})
    assert_receive "duckpanel: invalid shutdown_timeout_ms" <> _
    S.track(s, "x", "e")
    S.shutdown(s)
    assert_receive "duckpanel: " <> msg
    assert msg =~ "1"
    S.track(s, "x", "late")
    assert_receive "duckpanel: " <> _
    assert events(s) == []
  end

  defp serve(l) do
    {:ok, s} = :gen_tcp.accept(l, 8000)

    headers =
      Stream.repeatedly(fn ->
        {:ok, h} = :gen_tcp.recv(s, 0, 3000)
        h
      end)
      |> Enum.take_while(&(&1 != "\r\n"))
      |> Enum.join()

    [_, len] = Regex.run(~r/content-length: (\d+)/i, headers)
    :inet.setopts(s, packet: :raw)
    {:ok, b} = :gen_tcp.recv(s, String.to_integer(len), 3000)
    :gen_tcp.send(s, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    :gen_tcp.close(s)
    :zlib.gunzip(b)
  end

  defp beam(script) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        args: [
          "-pa",
          Application.app_dir(:duckpanel, "ebin"),
          "--no-halt",
          "-e",
          script <> "; IO.puts(:ready)"
        ]
      ])

    assert_receive {^port, {:data, "ready\n"}}, 5000
    {:os_pid, pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("kill", ["-TERM", to_string(pid)])
    assert_receive {^port, {:exit_status, status}}, 6000
    status
  end

  test "BEAM SIGTERM drains a supervised client and retains exit status", %{opts: o, listener: l} do
    baseline = beam(":ok")
    body = Task.async(fn -> serve(l) end)

    assert baseline ==
             beam("""
             Application.ensure_all_started(:duckpanel)
             {:ok,p}=DynamicSupervisor.start_child(Duckpanel.Supervisor,{Duckpanel.ServerClient,[key: "abc",endpoint: "#{o[:endpoint]}"]})
             Duckpanel.ServerClient.track(p,"x","termination")
             """)

    assert Task.await(body) =~ "termination"
  end

  test "groups apply only to the specified track", %{opts: o} do
    c = start_supervised!({S, o})
    groups = %{company: "acme"}
    S.track(c, "u", "with", %{}, groups: groups)
    S.track(c, "u", "without")
    S.track(c, "u", "invalid", %{}, groups: %{"Company" => "acme"})
    assert_receive "duckpanel: invalid groups"
    S.group(c, "user-2", "company", "acme", %{plan: "pro"})
    S.group(c, "u", "company", "acme", nil)
    S.group(c, "u", "company", nil, %{})
    assert_receive "duckpanel: invalid group"
    S.capture_error(c, RuntimeError.exception("x"), groups: groups)
    assert [first, second, invalid, set, %{"event" => "$error"} = error] = events(c)
    assert first["props"]["$groups"] == %{"company" => "acme"}
    assert invalid["event"] == "invalid"

    assert %{
             "event" => "$group_set",
             "distinct_id" => "user-2",
             "props" => %{
               "$group_type" => "company",
               "$group_id" => "acme",
               "$set" => %{"plan" => "pro"}
             }
           } = set

    for e <- [second, invalid, set, error], do: refute(Map.has_key?(e["props"], "$groups"))
  end
end
