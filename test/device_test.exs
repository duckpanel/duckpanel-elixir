defmodule Duckpanel.DeviceTest do
  use ExUnit.Case

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} = tags do
    owner = self()
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, listener} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)

    {:ok, client} =
      Duckpanel.start_link(
        Map.get(tags, :options, []) ++
          [
            name: :device,
            clock: fn -> Agent.get(clock, &Function.identity/1) end,
            ttl: %{days: 7},
            app_version: "1.2",
            project_key: "abc",
            endpoint: "http://127.0.0.1:#{port}/",
            storage_directory: dir,
            flush_interval: 600_000,
            logger: &send(owner, &1),
            before_send: fn report ->
              send(owner, {:report, report})
              report
            end
          ]
      )

    on_exit(fn ->
      GenServer.stop(client)
      File.rm_rf!(dir)
    end)

    %{
      port: port,
      client: client,
      clock: clock,
      advance: fn ms -> Agent.update(clock, &(&1 + ms)) end
    }
  end

  test "255 caller properties leave the session mark for the next event", %{client: c} do
    Duckpanel.track(c, "full", Map.new(1..255, &{"p#{&1}", 1}))
    assert_receive "duckpanel: more than 255 properties"
    Duckpanel.track(c, "next")

    assert [%{"event" => "next", "props" => %{"$session_start" => true}}] =
             :sys.get_state(c).events
  end

  test "first error budgets groups and the session mark before super properties", %{client: c} do
    Duckpanel.group(c, "company", "acme")
    # Nine report fields and the session ID fill the remaining ten slots.
    count = 255 - map_size(:sys.get_state(c).auto) - 10
    Duckpanel.register(c, Map.new(1..count, &{"p#{&1}", 1}))
    Duckpanel.capture_error(c, RuntimeError.exception("x"), [])
    assert [%{"event" => "$error", "props" => props}] = :sys.get_state(c).events
    assert map_size(props) <= 255
    assert props["$session_start"] == true
    assert props["$groups"] == %{"company" => "acme"}
  end

  test "only the first queued event starts a session", %{client: c} do
    Duckpanel.track(c, "a")
    Duckpanel.track(c, "b")
    assert [a, b] = :sys.get_state(c).events
    assert a["props"]["$session_start"] == true
    refute Map.has_key?(b["props"], "$session_start")
  end

  test "a refused track leaves the session mark", %{client: c} do
    Duckpanel.track(c, "")
    Duckpanel.track(c, "a")
    assert [%{"props" => %{"$session_start" => true}}] = :sys.get_state(c).events
  end

  test "reset starts a new session", %{client: c} do
    Duckpanel.track(c, "a")
    Duckpanel.reset(c)
    Duckpanel.track(c, "b")
    assert List.last(:sys.get_state(c).events)["props"]["$session_start"] == true
  end

  test "idle rollover marks the next event", %{client: c} do
    now = System.system_time(:millisecond)

    for time <- [now, now + 1_800_001] do
      GenServer.call(c, {:submit, {:track, "a", %{}, [], time}})
    end

    assert [_, b] = :sys.get_state(c).events
    assert b["props"]["$session_start"] == true
  end

  test "a timing can start a session", %{client: c} do
    Duckpanel.time(c, "job")
    Duckpanel.time_end(c, "job")

    assert [%{"event" => "$timing", "props" => %{"$session_start" => true}}] =
             :sys.get_state(c).events
  end

  test "an error can start a session", %{client: c} do
    Duckpanel.capture_error(c, RuntimeError.exception("x"), [])

    assert [%{"event" => "$error", "props" => %{"$session_start" => true}}] =
             :sys.get_state(c).events
  end

  test "before_send drop leaves the session mark", ctx do
    c = performance_client(ctx, before_send: fn _ -> nil end)
    Duckpanel.capture_error(c, RuntimeError.exception("x"), [])
    Duckpanel.track(c, "a")
    assert [%{"event" => "a", "props" => %{"$session_start" => true}}] = :sys.get_state(c).events
  end

  test "restart marks the first new event", ctx do
    c = performance_client(ctx, [])
    Duckpanel.track(c, "a")
    GenServer.stop(c)
    c = performance_client(ctx, [])
    Duckpanel.track(c, "b")

    assert %{"event" => "b", "props" => %{"$session_start" => true}} =
             List.last(:sys.get_state(c).events)
  end

  @tag options: [release: "r1", update_id: "u1", environment: "staging"]
  test "release fields on events and timings", %{client: c} do
    Duckpanel.track(c, "opened")
    Duckpanel.time(c, "job")
    Duckpanel.time_end(c, "job")
    assert [%{"event" => "opened"}, %{"event" => "$timing"}] = :sys.get_state(c).events

    for event <- :sys.get_state(c).events do
      assert %{"$release" => "r1", "$update_id" => "u1", "$environment" => "staging"} =
               event["props"]
    end

    Duckpanel.track(c, "custom", %{"$release" => "caller"})
    assert List.last(:sys.get_state(c).events)["props"]["$release"] == "caller"
  end

  @tag options: [environment: :production]
  test "production environment appears only on errors and release has no default", %{client: c} do
    Duckpanel.track(c, "opened")
    Duckpanel.capture_error(c, RuntimeError.exception("x"), [])

    assert [%{"props" => props}, %{"event" => "$error", "props" => error}] =
             :sys.get_state(c).events

    refute Map.has_key?(props, "$release")
    refute Map.has_key?(props, "$environment")
    assert error["$environment"] == "production"
  end

  test "register drops reserved properties", %{client: client} do
    Duckpanel.register(client, %{"$session_start" => "x", "plan" => "a"})
    assert_receive "duckpanel: $session_start is reserved, dropped"
    assert :sys.get_state(client).super == %{"plan" => "a"}
  end

  test "track drops reserved properties", %{client: client} do
    Duckpanel.track(client, "opened", %{
      "$session_start" => "x",
      :"$groups" => "y",
      "$utm_source" => "z"
    })

    assert [%{"event" => "opened", "props" => props}] = :sys.get_state(client).events

    assert props["$session_start"] == true
    assert_receive "duckpanel: $session_start is reserved, dropped"

    for key <- ~w($groups $utm_source) do
      warning = "duckpanel: #{key} is reserved, dropped"
      assert_receive ^warning
      refute Map.has_key?(props, key)
    end
  end

  test "track refuses SDK events and leaves user updates available", %{client: client} do
    for name <-
          ~w($error $timing $app_start $screen_load $web_vitals $hang $frame_stats $network_stats $group_set) do
      Duckpanel.track(client, name)
      warning = "duckpanel: #{name} is reserved"
      assert_receive ^warning
    end

    assert :sys.get_state(client).events == []
    Duckpanel.track(client, "opened")
    Duckpanel.increment(client, "count")
    Duckpanel.set_user_properties(client, %{tier: "a"})
    Duckpanel.set_once(client, %{source: "web"})
    Duckpanel.identify(client, "u")

    assert Enum.map(:sys.get_state(client).events, & &1["event"]) ==
             ~w(opened $add $set $set_once $identify)
  end

  test "capture supplies the mechanism before the hook and only known frame positions", %{
    client: client
  } do
    line = __ENV__.line + 3

    try do
      String.to_integer("x")
    rescue
      error -> Duckpanel.capture_error(client, error, __STACKTRACE__)
    end

    assert_receive {:report, %{"$mechanism" => "exception"}}
    assert [%{"event" => "$error", "props" => props}] = :sys.get_state(client).events
    assert props["$mechanism"] == "exception"
    [bif, caller | _] = props["$frames"]
    refute Map.has_key?(bif, "line")
    refute Map.has_key?(bif, "column")
    assert caller["line"] == line
    refute Map.has_key?(caller, "column")
  end

  test "timing uses only performance context and init TTL", %{client: c, advance: advance} do
    Duckpanel.register(c, %{"plan" => "pro", "$platform" => "super"})
    Duckpanel.time(c, "checkout")
    advance.(1234)
    Duckpanel.time_end(c, "checkout", %{cart: 3})
    s = :sys.get_state(c)
    assert [%{"event" => "$timing", "props" => props, "ttl_days" => 7}] = s.events

    assert props ==
             Map.merge(Map.take(s.auto, ~w($platform $os $os_version $app_version)), %{
               "$name" => "checkout",
               "$duration_ms" => 1234,
               "cart" => 3,
               "$session_start" => true,
               "$session_id" => s.session_id
             })

    assert props["$platform"] != "super"
    assert props["$app_version"] == "1.2"
    assert s.trail == []
  end

  test "restart replaces the start and end consumes it", %{client: c, advance: advance} do
    Duckpanel.time_end(c, "missing")
    assert_receive "duckpanel: timer missing not running"
    Duckpanel.time(c, "a")
    advance.(100)
    Duckpanel.time(:device, "a")
    assert_receive "duckpanel: timer a restarted"
    advance.(50)
    Duckpanel.time_end(:device, "a")
    Duckpanel.time_end(c, "a")
    assert_receive "duckpanel: timer a not running"
    assert [%{"props" => %{"$duration_ms" => 50}}] = :sys.get_state(c).events
  end

  test "reserved event names are valid timer names", %{client: c} do
    Duckpanel.time(c, "$error")
    assert Map.has_key?(:sys.get_state(c).timers, "$error")
  end

  test "only 100 valid names can run", %{client: c} do
    for name <- ["", 4, nil, <<255>>, String.duplicate("a", 256)] do
      Duckpanel.time(c, name)
      assert_receive "duckpanel: invalid timer name"
    end

    assert :sys.get_state(c).timers == %{}
    for i <- 0..100, do: Duckpanel.time(c, "t#{i}")
    assert_receive "duckpanel: too many timers"
    Duckpanel.time_end(c, "t100")
    assert_receive "duckpanel: timer t100 not running"
    Duckpanel.time_end(c, "t0")
    assert [%{"props" => %{"$name" => "t0"}}] = :sys.get_state(c).events
  end

  test "rounds half up and caps at one day", %{client: c, clock: clock, advance: advance} do
    for ms <- [1.4, 2.5, 86_400_000, 86_400_001] do
      Agent.update(clock, fn _ -> 0 end)
      Duckpanel.time(c, "a")
      advance.(ms)
      Duckpanel.time_end(c, "a")
    end

    assert_receive "duckpanel: invalid timer duration"
    assert Enum.map(:sys.get_state(c).events, & &1["props"]["$duration_ms"]) == [1, 3, 86_400_000]
  end

  test "invalid properties consume the timer", %{client: c} do
    for props <- [%{"$x" => 1}, %{x: String.duplicate("x", 8193)}, 4] do
      Duckpanel.time(c, "a")
      Duckpanel.time_end(c, "a", props)
      assert_receive "duckpanel: " <> _
      assert :sys.get_state(c).timers == %{}
    end

    assert :sys.get_state(c).events == []
  end

  test "opt out clears and ignores timers while reset keeps them", %{client: c} do
    Duckpanel.time(c, "a")
    Duckpanel.opt_out(c)
    Duckpanel.time(c, "b")
    Duckpanel.time_end(c, "missing")
    refute_received "duckpanel: " <> _
    assert :sys.get_state(c).events == []
    assert :sys.get_state(c).timers == %{}
    Duckpanel.opt_in(c)
    Duckpanel.time_end(c, "a")
    assert_receive "duckpanel: timer a not running"
    Duckpanel.time(c, "a")
    Duckpanel.reset(c)
    Duckpanel.time_end(c, "a")
    assert [%{"event" => "$timing"}] = :sys.get_state(c).events
  end

  test "default client warns before init" do
    assert ExUnit.CaptureIO.capture_io(:stderr, fn -> Duckpanel.time("a") end) =~
             "duckpanel: missing client"
  end

  test "default clock is monotonic" do
    clock = Duckpanel.Timing.clock([])
    first = clock.()
    assert clock.() >= first
  end

  test "ordinary events capture the current screen when queued", %{client: c} do
    Duckpanel.track(c, "opened")
    Duckpanel.screen(c, "Shop")
    Duckpanel.track(c, "viewed")
    Duckpanel.screen(c, "Cart")
    Duckpanel.track(c, "checkout")
    Duckpanel.identify(c, "u")
    Duckpanel.set_user_properties(c, %{tier: "a"})
    Duckpanel.set_once(c, %{source: "web"})
    Duckpanel.increment(c, "count")
    Duckpanel.track(c, "custom", %{"$screen_name" => "Override"})
    Duckpanel.time(c, "job")
    Duckpanel.time_end(c, "job")

    [opened, viewed, checkout, identify, set, once, add, custom, timing] =
      :sys.get_state(c).events

    refute Map.has_key?(opened["props"], "$screen_name")
    assert viewed["props"]["$screen_name"] == "Shop"

    for event <- [checkout, identify, set, once, add] do
      assert event["props"]["$screen_name"] == "Cart"
    end

    assert custom["props"]["$screen_name"] == "Override"
    assert timing["event"] == "$timing"
    refute Map.has_key?(timing["props"], "$screen_name")
  end

  test "screen appears in the hook and error trail", %{client: c} do
    Duckpanel.capture_error(c, RuntimeError.exception("first"), [])
    assert_receive {:report, first}
    refute Map.has_key?(first, "$screen_name")
    assert :ok = Duckpanel.screen(c, "Order 8841")
    Duckpanel.capture_error(c, RuntimeError.exception("second"), [])

    assert_receive {:report,
                    %{
                      "$screen_name" => "Order 8841",
                      "$trail" => [%{"kind" => "screen", "message" => "Order 8841", "t" => t}]
                    }}

    assert is_integer(t)
    assert List.last(:sys.get_state(c).events)["props"]["$screen_name"] == "Order 8841"
  end

  test "screen limits count code points and invalid names preserve the screen", %{client: c} do
    Duckpanel.screen(c, String.duplicate("x", 300))
    assert_receive "duckpanel: screen name cut to 200 characters"
    assert :sys.get_state(c).screen == String.duplicate("x", 200)
    ducks = String.duplicate("🦆", 200)
    Duckpanel.screen(c, ducks)

    for name <- ["", nil, <<255>>] do
      Duckpanel.screen(c, name)
      assert_receive "duckpanel: screen name required"
      assert :sys.get_state(c).screen == ducks
    end

    assert length(:sys.get_state(c).trail) == 2
  end

  test "screen survives reset and consent changes", %{client: c} do
    Duckpanel.screen(c, "Home")
    Duckpanel.reset(c)
    assert :sys.get_state(c).screen == "Home"
    Duckpanel.opt_out(c)
    Duckpanel.opt_in(c)
    assert :sys.get_state(c).screen == "Home"
    Duckpanel.opt_out(c)
    Duckpanel.screen(c, "Settings")
    assert %{screen: "Settings", trail: []} = :sys.get_state(c)
    Duckpanel.opt_in(c)
    assert %{screen: "Settings", trail: []} = :sys.get_state(c)
  end

  @defaults %{
    app_start: true,
    screen_load: true,
    web_vitals: true,
    hangs: true,
    frames: true,
    network: true
  }

  defp performance_client(%{tmp_dir: dir, port: port}, opts) do
    owner = self()

    {:ok, pid} =
      Duckpanel.start_link(
        [
          name: :performance_device,
          project_key: "abc",
          endpoint: "http://127.0.0.1:#{port}/",
          storage_directory: dir,
          logger: &send(owner, &1)
        ] ++ opts
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  test "performance defaults and overrides", ctx do
    for opts <- [
          [],
          [performance: nil],
          [performance: %{frames: false}],
          [performance: %{"frames" => false}],
          [performance: [frames: false]]
        ] do
      pid = performance_client(ctx, opts)
      state = :sys.get_state(pid)
      assert state.performance == %{@defaults | frames: is_nil(opts[:performance])}
      assert state.performance_sample_rate == 1
      refute_received "duckpanel: " <> _
      GenServer.stop(pid)
    end
  end

  test "invalid performance resets all switches", ctx do
    for value <- [
          "x",
          %{frames: "no"},
          %{bogus: true, frames: false},
          [:frames],
          %URI{},
          [{:frames, false} | :bad]
        ] do
      pid = performance_client(ctx, performance: value)
      assert_received "duckpanel: invalid performance, using defaults"
      assert :sys.get_state(pid).performance == @defaults
      GenServer.stop(pid)
    end
  end

  test "performance sample rate validation", ctx do
    invalid = "duckpanel: invalid performance_sample_rate, using 1"
    clamped = "duckpanel: performance_sample_rate clamped to 0–1"

    for {value, expected, warning} <- [
          {1.5, 1, clamped},
          {-1, 0, clamped},
          {"x", 1, invalid},
          {true, 1, invalid},
          {nil, 1, invalid},
          {0.25, 0.25, nil},
          {0, 0, nil}
        ] do
      pid = performance_client(ctx, performance_sample_rate: value)
      if warning, do: assert_received(^warning)
      refute_received "duckpanel: " <> _
      assert :sys.get_state(pid).performance_sample_rate == expected
      GenServer.stop(pid)
    end
  end

  test "sample survives restart and identity and consent changes", ctx do
    pid = performance_client(ctx, [])
    %{sample: sample, path: path} = :sys.get_state(pid)
    assert is_float(sample) and sample >= 0 and sample < 1
    assert :json.decode(File.read!(path))["sample"] == sample
    GenServer.stop(pid)
    pid = performance_client(ctx, [])
    assert :sys.get_state(pid).sample == sample

    for action <- [:reset, :opt_out, :opt_in] do
      apply(Duckpanel, action, [pid])
      assert :sys.get_state(pid).sample == sample
    end
  end

  test "missing and invalid samples are replaced without losing queued events", ctx do
    path =
      Duckpanel.Storage.path(
        name: :performance_device,
        project_key: "abc",
        storage_directory: ctx.tmp_dir
      )

    event = %{"event" => "opened", "props" => %{}, "distinct_id" => "id", "time" => 1}

    for extra <- [
          %{},
          %{"sample" => "x"},
          %{"sample" => 2},
          %{"sample" => 1.0},
          %{"sample" => -0.1},
          %{"sample" => 0}
        ] do
      File.write!(
        path,
        :json.encode(Map.merge(extra, %{events: [event], batches: [], dropped: 0}))
      )

      pid = performance_client(ctx, [])
      assert :sys.get_state(pid).events == [event]
      sample = :json.decode(File.read!(path))["sample"]
      assert is_float(sample) and sample >= 0 and sample < 1
      Duckpanel.opt_out(pid)
      GenServer.stop(pid)
    end
  end

  test "groups persist until forgotten or reset", ctx do
    c = performance_client(ctx, [])
    Duckpanel.track(c, "before")
    Duckpanel.screen(c, "Shop")
    Duckpanel.group(c, "company", "acme", %{plan: "pro"})
    Duckpanel.group(c, "team", "t1")
    Duckpanel.track(c, "both")
    assert [before, set, both] = :sys.get_state(c).events
    refute Map.has_key?(before["props"], "$groups")
    company = %{"company" => "acme"}
    assert set["event"] == "$group_set"

    assert %{
             "$screen_name" => "Shop",
             "$group_type" => "company",
             "$group_id" => "acme",
             "$set" => %{"plan" => "pro"},
             "$groups" => ^company
           } = set["props"]

    assert both["props"]["$groups"] == Map.put(company, "team", "t1")
    Duckpanel.group(c, "team", nil)
    GenServer.stop(c)
    c = performance_client(ctx, [])
    Duckpanel.track(c, "after")
    Duckpanel.capture_error(c, RuntimeError.exception("x"), [])
    Duckpanel.time(c, "job")
    Duckpanel.time_end(c, "job")

    assert [after_restart, %{"event" => "$error"} = error, %{"event" => "$timing"} = timing] =
             Enum.take(:sys.get_state(c).events, -3)

    assert after_restart["props"]["$groups"] == company
    assert error["props"]["$groups"] == company
    refute Map.has_key?(timing["props"], "$groups")
    Duckpanel.opt_out(c)
    Duckpanel.group(c, "company", "ignored")
    Duckpanel.opt_in(c)
    Duckpanel.track(c, "kept")
    Duckpanel.reset(c)
    Duckpanel.track(c, "cleared")
    assert [kept, cleared] = :sys.get_state(c).events
    assert kept["props"]["$groups"] == company
    refute Map.has_key?(cleared["props"], "$groups")
  end

  test "invalid groups leave accounts and queue unchanged", %{client: c} do
    groups = Map.new(~w(a b c d e), &{&1, "1"})
    for {type, id} <- groups, do: Duckpanel.group(c, type, id)

    for {type, id, props} <- [
          {"Company", "2", %{}},
          {"a", "", %{}},
          {"a", String.duplicate("é", 256), %{}},
          {"sixth", "2", %{}},
          {"a", "2", []}
        ] do
      Duckpanel.group(c, type, id, props)
      assert_receive "duckpanel: invalid group"
    end

    Duckpanel.track(c, "unchanged")
    assert [%{"props" => %{"$groups" => ^groups}}] = :sys.get_state(c).events
  end
end

defmodule Duckpanel.RouteTest do
  use ExUnit.Case

  test "screen warns before init" do
    assert ExUnit.CaptureIO.capture_io(:stderr, fn -> Duckpanel.screen("Home") end) =~
             "duckpanel: missing client"
  end

  test "route names mask only complete dynamic segments without a client" do
    for {route, expected} <- [
          {"/orders/8841", "/orders/*"},
          {"/orders/8841?tab=items", "/orders/*"},
          {"/docs/v1/intro#top", "/docs/v1/intro"},
          {"/settings/profile", "/settings/profile"},
          {"/u/3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f/edit", "/u/*/edit"},
          {"/blog/2024/12/my-post", "/blog/*/*/my-post"},
          {"/level_1", "/level_1"},
          {"/", "/"},
          {"abcDEF123456ghiJKL", "*"},
          {"deadbeefcafe/report-2024/v1/١٢٣", "deadbeefcafe/report-2024/v1/١٢٣"},
          {"//abcdef123456/", "//*/"},
          {"?x", "/"},
          {nil, "/"}
        ] do
      assert Duckpanel.route_name(route) == expected
    end
  end
end
