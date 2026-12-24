defmodule Duckpanel.DeviceTest do
  use ExUnit.Case

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    owner = self()
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, listener} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)

    {:ok, client} =
      Duckpanel.start_link(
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
      )

    on_exit(fn ->
      GenServer.stop(client)
      File.rm_rf!(dir)
    end)

    %{client: client, clock: clock, advance: fn ms -> Agent.update(clock, &(&1 + ms)) end}
  end

  test "track refuses SDK events and leaves user updates available", %{client: client} do
    for name <-
          ~w($error $timing $app_start $screen_load $web_vitals $hang $frame_stats $network_stats) do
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
end
