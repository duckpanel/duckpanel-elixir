defmodule Duckpanel.DeviceTest do
  use ExUnit.Case

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)

    {:ok, client} =
      Duckpanel.start_link(
        name: :device,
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

    %{client: client}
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
end
