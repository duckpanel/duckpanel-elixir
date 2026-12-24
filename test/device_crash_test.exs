defmodule Duckpanel.DeviceCrashTest do
  use ExUnit.Case
  @moduletag :tmp_dir
  @moduletag capture_log: true

  defp client(dir, opts) do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    defaults = [
      name: :device_crash,
      project_key: "abc",
      storage_directory: dir,
      endpoint: "http://127.0.0.1:#{port}/",
      flush_interval: 600_000,
      logger: &send(owner, &1),
      before_send: fn report ->
        send(owner, {:report, report})
        report
      end
    ]

    {:ok, pid} = Duckpanel.start_link(Keyword.merge(defaults, opts))

    on_exit(fn ->
      GenServer.stop(pid)
      File.rm_rf!(dir)
    end)

    assert :sys.get_state(pid).events == []
    {pid, listener}
  end

  defmodule StoppingServer do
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

  test "requested exits leave crash capture and existing log handlers alone", %{tmp_dir: dir} do
    owner = self()
    :ok = :logger.add_handler(LogHandler, LogHandler, %{config: owner})
    on_exit(fn -> :logger.remove_handler(LogHandler) end)

    client(dir, capture_errors: true)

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
      {:ok, server} = GenServer.start(StoppingServer, nil)
      assert_exit(server, reason, fn -> GenServer.cast(server, {:stop, reason}) end)
    end

    {:ok, server} = GenServer.start(StoppingServer, nil)
    assert_exit(server, :shutdown, fn -> GenServer.stop(server, :shutdown) end)

    for {shutdown, reason} <- [{5000, :shutdown}, {:brutal_kill, :killed}] do
      child = Supervisor.child_spec({StoppingServer, :trap}, shutdown: shutdown)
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

  test "crashes are queued while delivery is blocked and manual errors remain handled", %{
    tmp_dir: dir
  } do
    {pid, listener} = client(dir, capture_errors: true)
    Duckpanel.track(pid, "first")
    send(pid, :tick)
    assert {:ok, socket} = :gen_tcp.accept(listener, 3000)
    assert {:ok, "POST " <> _} = :gen_tcp.recv(socket, 0, 3000)
    Duckpanel.screen(pid, "Home")
    spawn(fn -> raise "automatic" end)
    Task.start(fn -> raise "task failure" end)

    for message <- ["automatic", "task failure"] do
      assert_receive {:report,
                      %{
                        "$error_message" => ^message,
                        "$handled" => false,
                        "$fatal" => true,
                        "$mechanism" => "exception",
                        "$screen_name" => "Home",
                        "$trail" => [_ | _]
                      }},
                     2000
    end

    state = :sys.get_state(pid)
    assert state.flight
    assert Enum.count(state.events, &(&1["event"] == "$error")) == 2
    :gen_tcp.close(socket)
    Duckpanel.capture_error(pid, RuntimeError.exception("manual"), [])
    assert_receive {:report, %{"$handled" => true}}
    refute_receive {:report, _}
  end

  for opts <- [[], [capture_errors: "yes"], [capture_errors: true, opt_out_by_default: true]] do
    test "ignores crashes with #{inspect(opts)}", %{tmp_dir: dir} do
      {client, _} = client(dir, unquote(opts))
      {pid, ref} = spawn_monitor(fn -> raise "ignored" end)
      assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _}}, 2000
      refute_receive {:report, _}
      assert :sys.get_state(client).events == []
    end
  end

  test "a failing callback warns and drops the crash", %{tmp_dir: dir} do
    {pid, _} = client(dir, capture_errors: true, before_send: fn _ -> raise "callback" end)
    spawn(fn -> raise "automatic" end)
    assert_receive "duckpanel: invalid error report or before_send callback", 2000
    assert :sys.get_state(pid).events == []
  end
end
