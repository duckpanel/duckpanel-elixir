defmodule Duckpanel.DeliveryTest do
  use ExUnit.Case
  alias Duckpanel.Transport

  setup do
    owner = self()

    dir =
      Path.join(
        System.tmp_dir!(),
        "duck-#{System.unique_integer([:positive])}-#{System.system_time()}"
      )

    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])
    {:ok, p} = :inet.port(l)
    server = spawn_link(fn -> accept(l, owner) end)
    Process.put(:server, server)

    on_exit(fn ->
      Process.exit(server, :kill)
      File.rm_rf!(dir)
    end)

    %{
      opts: [
        name: :delivery,
        project_key: "abc",
        endpoint: "http://127.0.0.1:#{p}/",
        storage_directory: dir,
        logger: &send(owner, &1)
      ]
    }
  end

  defp accept(l, owner) do
    case :gen_tcp.accept(l) do
      {:ok, s} ->
        {:ok, line} = :gen_tcp.recv(s, 0)

        headers =
          Stream.repeatedly(fn ->
            {:ok, h} = :gen_tcp.recv(s, 0)
            String.downcase(h)
          end)
          |> Enum.take_while(&(&1 != "\r\n"))
          |> Enum.join()

        [_, len] = Regex.run(~r/content-length: (\d+)/, headers)
        :ok = :inet.setopts(s, packet: :raw)
        {:ok, b} = :gen_tcp.recv(s, String.to_integer(len))
        send(owner, {line, headers, b})

        receive do
          code ->
            :gen_tcp.send(
              s,
              "HTTP/1.1 #{code} Result\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            )
        end

        :gen_tcp.close(s)
        accept(l, owner)

      _ ->
        :ok
    end
  end

  defp client(opts, extra \\ []) do
    {:ok, p} = Duckpanel.start_link(Keyword.merge(opts, extra))
    on_exit(fn -> if Process.alive?(p), do: GenServer.stop(p) end)
    p
  end

  defp request(code, timeout \\ 3000) do
    assert_receive {"POST /v1/batch?key=abc HTTP/1.1\r\n", h, b}, timeout
    assert h =~ "application/json"
    assert h =~ "content-encoding: gzip"
    b = :zlib.gunzip(b)
    assert b =~ "batch_id"
    if code, do: send(Process.get(:server), code)
    b
  end

  test "clamps, interval, wire and shutdown", %{opts: o} do
    p = client(o, flush_at: 501, flush_interval: 0, max_queued_events: 1, ttl: %{})
    for _ <- 1..4, do: assert_receive("duckpanel: " <> _)
    assert %{flush_at: 500, flush_interval: 1000, max_queued_events: 100} = :sys.get_state(p)
    Duckpanel.track(p, "first")
    refute_receive {_, _, _}, 300

    assert %{
             "events" => [%{"event" => "first", "props" => %{}, "time" => t, "distinct_id" => id}],
             "sdk" => %{"name" => "elixir"}
           } = :json.decode(request(204))

    assert is_integer(t) and id != ""
    Duckpanel.track(p, "last")
    task = Task.async(fn -> GenServer.stop(p) end)
    assert request(200) =~ "last"
    Task.await(task)
  end

  test "serial delivery, frozen retries and permanent rejection", %{opts: o} do
    p = client(o, flush_at: 1)
    Duckpanel.track(p, "a")
    body = request(nil)
    Duckpanel.track(p, "b")
    assert %{batches: [first, second], flight: {_, id}} = :sys.get_state(p, 500)
    assert first.id == id and second.id != id
    assert {:error, :timeout} = Duckpanel.flush(p, 20)
    send(Process.get(:server), 429)
    refute request(400) == body
    refute_receive {_, _, _}, 500
    assert request(503) == body
    assert request(200) == body
    assert :ok = Duckpanel.flush(p, 1000)
    refute_receive {_, _, _}
  end

  test "timeout retries and restart makes saved batches due", %{opts: o} do
    p = client(o, flush_at: 1, request_timeout: 100)
    Duckpanel.track(p, "slow")
    b = request(nil)
    Process.sleep(250)
    send(Process.get(:server), 200)
    assert request(500) == b
    :ok = Duckpanel.flush(p, 1000)
    GenServer.stop(p)
    client(o)
    assert request(200, 600) == b
  end

  test "garbage warns once", %{opts: o} do
    GenServer.stop(client(o))
    [file] = Path.wildcard(o[:storage_directory] <> "/*.json")
    File.write!(file, "{")
    client(o)
    assert_receive "duckpanel: " <> _
    refute_receive "duckpanel: " <> _
  end

  test "evicts oldest events and reports drops once", %{opts: o} do
    p = client(o, flush_at: 500, max_queued_events: 100)
    for i <- 1..103, do: Duckpanel.track(p, "e#{i}")
    task = Task.async(fn -> Duckpanel.flush(p, 3000) end)
    %{"events" => events, "sdk" => %{"dropped" => 3}} = :json.decode(request(200))
    assert length(events) == 100
    assert hd(events)["event"] == "e4"
    Task.await(task)
    Duckpanel.track(p, "again")
    task = Task.async(fn -> Duckpanel.flush(p, 3000) end)
    refute request(200) =~ "dropped"
    Task.await(task)
  end

  test "evicts whole built batches first", %{opts: o} do
    p = client(o, flush_at: 60, max_queued_events: 100)
    for i <- 1..101, do: Duckpanel.track(p, "e#{i}")
    task = Task.async(fn -> Duckpanel.flush(p, 3000) end)
    request(500)
    %{"events" => events, "sdk" => %{"dropped" => 60}} = :json.decode(request(200))
    assert length(events) == 41
    Task.await(task)
  end

  test "concurrent producers deliver every number once", %{opts: o} do
    p = client(o, flush_at: 500)

    0..7
    |> Task.async_stream(fn n ->
      for i <- 1..500, do: Duckpanel.track(p, "number", %{"n" => n * 500 + i})
    end)
    |> Stream.run()

    ids = for _ <- 1..8, e <- :json.decode(request(200, 15_000))["events"], do: e["props"]["n"]
    assert Enum.sort(ids) == Enum.to_list(1..4000)
    assert :ok = Duckpanel.flush(p, 5000)
  end

  test "default client keeps initial settings", %{opts: o} do
    {:ok, p} = Duckpanel.init("abc", o)
    on_exit(fn -> GenServer.stop(p) end)
    assert {:ok, ^p} = Duckpanel.init("new", Keyword.put(o, :flush_at, 1))
    assert_receive "duckpanel: " <> _

    assert %{
             flush_at: 50,
             flush_interval: 10_000,
             max_queued_events: 10_000,
             request_timeout: 30_000
           } = :sys.get_state(p)

    Duckpanel.track("default")
    task = Task.async(fn -> Duckpanel.flush(3000) end)
    assert request(200) =~ "default"
    assert :ok = Task.await(task)
  end

  test "jitter and cap" do
    for {n, base} <- [{0, 1000}, {1, 2000}, {99, 300_000}],
        do: assert(Transport.delay(n) in round(base * 0.8)..round(base * 1.2))
  end

  test "identity, updates, trail and reset retain queued events", %{opts: o} do
    p = client(o)
    anon = Duckpanel.distinct_id(p)
    assert anon =~ ~r/^[0-9a-f-]{14}4...-[89ab]/
    Duckpanel.register(p, %{tier: "a"})
    Duckpanel.identify(p, "")
    assert_receive "duckpanel: " <> _
    Duckpanel.identify(:delivery, "u")
    Duckpanel.identify(p, "u")
    Duckpanel.set_user_properties(p, %{"a" => 1})
    Duckpanel.set_once(p, %{"b" => 2})
    Duckpanel.increment(:delivery, "n")
    s = :sys.get_state(p)
    assert Enum.map(s.trail, & &1["message"]) == ~w($identify $set $set_once $add)
    assert Enum.all?(s.events, &(&1["distinct_id"] == "u"))

    assert Enum.map(s.events, & &1["props"][&1["event"]]) == [
             nil,
             %{"a" => 1},
             %{"b" => 2},
             %{"n" => 1}
           ]

    assert hd(s.events)["props"]["$anon_distinct_id"] == anon
    assert hd(s.trail)["data"]["$anon_distinct_id"] == anon
    Duckpanel.reset(p)
    r = :sys.get_state(p)
    assert r.distinct_id != anon and r.distinct_id != "u"
    assert r.events == s.events and r.session_id != s.session_id
    assert r.trail == [] and r.super == %{}
    Duckpanel.opt_out(p)
  end

  test "restart preserves identity, super properties and frozen lifetime", %{opts: o} do
    p = client(o, ttl: %{days: 5})
    anon = Duckpanel.distinct_id(p)
    Duckpanel.register(p, %{"tier" => "a"})
    Duckpanel.identify(p, "u")
    Duckpanel.track(p, "short", %{}, ttl: %{days: 2})
    Duckpanel.track(p, "long", %{}, ttl: %{days: 9})
    Duckpanel.track(p, "$internal", %{}, ttl: %{days: 1})
    session = :sys.get_state(p).session_id
    task = Task.async(fn -> GenServer.stop(p) end)
    body = request(500)
    Task.await(task)
    q = client(o)
    assert request(200) == body
    assert Enum.map(:json.decode(body)["events"], & &1["ttl_days"]) == [5, 2, 5, 5]
    assert Duckpanel.distinct_id(q) == "u"
    Duckpanel.identify(q, "v")
    [e] = :sys.get_state(q).events
    assert %{"tier" => "a", "$anon_distinct_id" => ^anon} = e["props"]
    assert e["props"]["$session_id"] != session
    Duckpanel.opt_out(q)
  end

  test "merge order, validation and idle boundary", %{opts: o} do
    p = client(o, app_version: "7")
    Duckpanel.register(p, %{"$os" => "bad", "$session_id" => "bad", tier: 1})
    Duckpanel.track(p, "too many", Map.new(1..254, &{to_string(&1), 1}))
    assert_receive "duckpanel: more than 255 properties"

    for t <- [0, 1_800_000, 3_600_001],
        do: GenServer.cast(p, {:track, "a", %{"tier" => 2}, [], t})

    Duckpanel.track(p, "b", %{"$os" => "caller"})
    [a, b, c, d] = Enum.map(:sys.get_state(p).events, & &1["props"])
    assert a["tier"] == 2 and a["$app_version"] == "7"
    assert a["$os"] == a["$platform"] and a["$os"] in ~w(macos linux windows)
    assert a["$session_start"] and not Map.has_key?(b, "$session_start") and c["$session_start"]
    assert a["$session_id"] != "bad" and Map.delete(a, "$session_start") == b
    assert b["$session_id"] != c["$session_id"]
    assert d["$os"] == "caller"
    Duckpanel.opt_in(p)
    assert :sys.get_state(p).trail == []
    Duckpanel.opt_out(p)
  end

  test "out clears pending sends, survives restart and permits reset", %{opts: o} do
    p = client(o, flush_at: 1)
    Duckpanel.track(p, "first")
    request(nil)
    Duckpanel.track(p, "second")
    Duckpanel.opt_out(p)
    assert Duckpanel.opted_out?(p)
    assert %{events: [], batches: [], trail: [], dropped: 0} = :sys.get_state(p)
    Duckpanel.opt_in(p)
    send(Process.get(:server), 500)
    assert :ok = Duckpanel.flush(p)
    refute_receive {_, _, _}, 1300
    Duckpanel.opt_out(p)
    GenServer.stop(p)
    q = client(o)
    assert Duckpanel.opted_out?(q)
    id = Duckpanel.distinct_id(q)
    Duckpanel.identify(q, "x")
    Duckpanel.track(q, "")
    Duckpanel.register(q, %{x: 1})
    Duckpanel.increment(q, "x")
    assert Duckpanel.distinct_id(q) == id
    Duckpanel.reset(q)
    assert Duckpanel.distinct_id(q) != id
    assert %{events: [], super: %{}, trail: []} = :sys.get_state(q)
    refute_receive "duckpanel: " <> _
    Duckpanel.opt_in(q)
    GenServer.stop(q)
    refute Duckpanel.opted_out?(client(o, opt_out_by_default: true))
  end

  test "default out wipes unchosen saved work before startup", %{opts: o} do
    p = client(o, flush_at: 1)
    Duckpanel.track(p, "offline")
    request(500)
    Duckpanel.flush(p)
    GenServer.stop(p)
    q = client(o, opt_out_by_default: true)
    assert Duckpanel.opted_out?(q)
    GenServer.stop(q)
    refute Duckpanel.opted_out?(client(o))
    refute_receive {_, _, _}
  end

  test "host metadata excludes the SDK and converts locale" do
    assert Duckpanel.Metadata.locale("en_US.UTF-8") == "en-US"
    assert Duckpanel.Metadata.version(:duckpanel) == nil
    assert Duckpanel.Metadata.version(:elixir) == System.version()
  end

  test "manual reports persist synchronously with app frames and trail", %{opts: o} do
    p = client(o, capture_errors: false, release: "v2", environment: "development")
    Duckpanel.identify(p, "id")
    Duckpanel.track(p, "click", %{x: 1})
    path = :sys.get_state(p).path
    e = RuntimeError.exception("oops")
    Duckpanel.capture_error(:delivery, e, [], %{detail: String.duplicate("x", 9000)})
    Duckpanel.capture_error(p, e, [])

    [_, _, %{"event" => "$error", "props" => a}, %{"props" => b}] =
      Duckpanel.Storage.load(path, nil).events

    assert %{
             "$handled" => true,
             "$fatal" => false,
             "$error_type" => "RuntimeError",
             "$error_message" => "oops",
             "$release" => "v2",
             "$environment" => "development",
             "$session_id" => _,
             "$os" => _
           } = a

    refute Map.has_key?(a, "$app_version")
    assert byte_size(a["$context"]["detail"]) == 9000

    assert [%{"message" => "$identify"}, %{"message" => "click", "data" => %{"x" => 1}}] =
             a["$trail"]

    frame = hd(a["$frames"])
    assert frame["file"] =~ "delivery_test.exs"
    assert frame["in_app"]
    assert hd(b["$frames"])["line"] == frame["line"] + 1
    Duckpanel.opt_out(p)
    Duckpanel.capture_error(p, e, [])
    assert :sys.get_state(p).events == []
  end

  test "hook drops before counting and limits edits by their final fingerprint", %{opts: o} do
    hook = fn
      %{"$error_message" => "skip"} -> nil
      %{"$error_message" => "bad"} -> raise "hook"
      r -> Map.put(r, "$error_message", "skip")
    end

    p = client(o, before_send: hook)

    for m <- ["bad", "skip" | Enum.map(1..7, &to_string/1)],
        do: Duckpanel.capture_error(p, RuntimeError.exception(m), [])

    assert_receive "duckpanel: " <> _
    events = :sys.get_state(p).events
    assert length(events) == 5
    assert Enum.all?(events, &(&1["props"]["$error_message"] == "skip"))
  end

  test "UTF-8 and serialized limits include super properties", %{opts: o} do
    p = client(o)
    Duckpanel.register(p, Map.new(1..9, &{to_string(&1), String.duplicate("x", 8000)}))
    huge = String.duplicate("€", 3000)
    stack = List.duplicate({__MODULE__, :example, 0, [file: huge, line: 3]}, 110)
    Duckpanel.capture_error(p, RuntimeError.exception(huge), stack)
    [%{"props" => r}] = :sys.get_state(p).events
    assert byte_size(Duckpanel.Wire.encode(r)) <= 65_536
    refute r["1"]
    assert byte_size(r["$error_message"]) == 8190
    assert length(r["$frames"]) in 1..99
    assert byte_size(hd(r["$frames"])["file"]) == 1023
  end

  test "a burst shares one short save window", %{opts: o} do
    p = client(o)
    path = :sys.get_state(p).path
    for i <- 1..10, do: Duckpanel.track(p, "burst", %{i: i})
    assert length(:sys.get_state(p).events) == 10
    assert Duckpanel.Storage.load(path, nil).events == []
    Process.sleep(200)
    assert length(Duckpanel.Storage.load(path, nil).events) == 10
    Duckpanel.opt_out(p)
  end

  test "named clients isolate consent and queues while flush awaits delivery", %{opts: o} do
    a = client(o)
    b = client(o, name: :second)
    Duckpanel.opt_out(a)
    refute Duckpanel.opted_out?(b)
    Duckpanel.track(a, "ignored")
    Duckpanel.track(b, "delivered")
    task = Task.async(fn -> Duckpanel.flush(b, 3000) end)
    assert [%{"event" => "delivered"}] = :json.decode(request(nil))["events"]
    assert Task.yield(task, 20) == nil
    assert :ok = Duckpanel.flush(a)
    send(Process.get(:server), 200)
    assert :ok = Task.await(task)
  end

  defp kill_client(p) do
    ref = Process.monitor(p)
    Process.exit(p, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
  end

  @tag capture_log: true
  test "kill after track recovers complete lines and ignores a torn tail", %{opts: o} do
    p = client(o)
    path = Duckpanel.Storage.path(o) <> ".journal"
    Duckpanel.track(p, "saved")
    kill_client(p)
    File.write!(path, "{", [:append])
    q = client(o)
    assert [%{"event" => "saved"}] = :sys.get_state(q).events
    assert File.read!(path) == ""
    Duckpanel.opt_out(q)
  end

  @tag capture_log: true
  test "a failed startup snapshot leaves recovered and new events replayable", %{opts: o} do
    path = Duckpanel.Storage.path(o)
    File.mkdir_p!(path <> ".tmp")
    event = %{"event" => "earlier", "props" => %{}, "time" => 1, "distinct_id" => "id"}
    File.write!(path <> ".journal", [:json.encode([1, event]), "\n{"])
    p = client(o)
    assert_receive "duckpanel: cannot save state"
    Duckpanel.track(p, "later")
    kill_client(p)
    File.rmdir!(path <> ".tmp")
    q = client(o)
    assert [^event, %{"event" => "later"}] = :sys.get_state(q).events
    Duckpanel.opt_out(q)
  end

  test "failed tail repair warns once and disables journal writes for the run", %{opts: o} do
    journal = Duckpanel.Storage.path(o) <> ".journal"
    File.mkdir_p!(journal <> ".tmp")
    File.write!(journal, "{")
    p = client(o)
    assert_receive "duckpanel: cannot repair event journal"
    File.rmdir!(journal <> ".tmp")
    File.mkdir!(Duckpanel.Storage.path(o) <> ".tmp")
    Duckpanel.track(p, "one")
    Duckpanel.track(p, "two")
    assert length(:sys.get_state(p).events) == 2
    assert File.read!(journal) == ""
    refute_received "duckpanel: cannot repair event journal"
    Duckpanel.opt_out(p)
  end

  @tag capture_log: true
  test "kill after snapshot rename before journal truncation replays only once", %{opts: o} do
    p = client(o)
    Duckpanel.track(p, "once")
    journal = Duckpanel.Storage.path(o) <> ".journal"
    assert File.read!(journal) != ""
    ref = Process.monitor(p)

    catch_exit(
      :sys.replace_state(p, fn s ->
        :ok = Duckpanel.Storage.snapshot(s)
        Process.exit(self(), :kill)
      end)
    )

    assert_receive {:DOWN, ^ref, _, _, :killed}
    assert File.read!(journal) != ""
    q = client(o)
    assert [%{"event" => "once"}] = :sys.get_state(q).events
    assert File.read!(journal) == ""
    Duckpanel.opt_out(q)
  end
end
