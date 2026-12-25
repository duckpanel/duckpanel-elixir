defmodule Duckpanel.ServerAdapter do
  @moduledoc false
  alias Duckpanel.ServerClient

  @options ~w(flush_at max_queued_events shutdown_timeout_ms default_props groups ttl time capture_errors environment release debug_id update_id)a

  def run do
    Application.put_env(:duckpanel, :logger, fn line -> write(%{warning: line}) end)

    write(%{
      hello: %{
        sdk: Duckpanel.sdk_name(),
        version: Duckpanel.version(),
        contract: "1.3",
        capabilities:
          ~w(server context signals gzip exceptions instances await_flush groups release_on_events),
        skips: %{}
      }
    })

    Enum.reduce(IO.stream(:stdio, :line), %{}, fn line, handles ->
      %{"id" => id, "cmd" => cmd} = args = :json.decode(line)
      handles = reply(id, cmd, args, handles)
      if cmd == "close", do: System.halt()
      handles
    end)
  end

  defp write(message), do: IO.puts(IO.iodata_to_binary(:json.encode(message)))

  defp reply(id, cmd, a, handles) do
    client =
      case a["context"] do
        handle when is_binary(handle) -> Map.fetch!(handles, handle)
        _ -> ServerClient
      end

    bound = if is_struct(client, ServerClient), do: client.id

    result =
      case cmd do
        "time_end" ->
          ServerClient.time_end(Map.fetch!(handles, a["timer"]), Map.get(a, "props", %{}))

        _ ->
          execute(cmd, a, client, Map.get(a, "distinct_id", bound))
      end

    if cmd in ["context", "time"] do
      handle = Integer.to_string(map_size(handles))
      write(%{id: id, ok: true, value: handle})
      Map.put(handles, handle, result)
    else
      value = if cmd in ["ttl_days", "endpoint"], do: result, else: :null
      write(%{id: id, ok: true, value: value})
      handles
    end
  rescue
    e ->
      write(%{id: id, ok: false, error: Exception.message(e)})
      handles
  end

  defp options(a) do
    opts = Map.get(a, "options", %{})

    keys = [
      {"flush_interval_ms", :flush_interval} | Enum.map(@options, &{Atom.to_string(&1), &1})
    ]

    for {key, name} <- keys, Map.has_key?(opts, key), do: {name, opts[key]}
  end

  defp nullable(:null), do: nil
  defp nullable(value), do: value

  defp endpoint(%{"endpoint" => :null}), do: nil
  defp endpoint(args), do: args["endpoint"]

  defp execute("endpoint", a, _, _), do: Duckpanel.Endpoint.resolve(endpoint(a)) || :null

  defp execute("init", a, _, _) do
    opts =
      [
        name: ServerClient,
        clock: fn -> :persistent_term.get({__MODULE__, :now}, 0) end,
        key: a["key"],
        endpoint: endpoint(a["options"] || %{})
      ] ++ options(a)

    case DynamicSupervisor.start_child(Duckpanel.Supervisor, {ServerClient, opts}) do
      :ignore -> :ok
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      {:error, reason} -> raise "init failed: #{inspect(reason)}"
    end
  end

  defp execute("clock", a, _, _) do
    key = {__MODULE__, :now}
    :persistent_term.put(key, :persistent_term.get(key, 0) + a["advance_ms"])
  end

  defp execute("context", a, _, _),
    do: ServerClient.context(ServerClient, a["distinct_id"], Map.get(a, "props", %{}))

  defp execute("time", a, %ServerClient{} = c, _) when not is_map_key(a, "distinct_id"),
    do: ServerClient.time(c, a["name"])

  defp execute("time", a, c, id), do: ServerClient.time(c, id, a["name"])

  defp execute("group", a, c, id),
    do: ServerClient.group(c, id, a["type"], nullable(a["group_id"]), Map.get(a, "props"))

  defp execute("track", a, c, id),
    do: ServerClient.track(c, id, a["event"], Map.get(a, "props", %{}), options(a))

  defp execute("set", a, c, id), do: ServerClient.set_user_properties(c, id, a["props"])
  defp execute("set_once", a, c, id), do: ServerClient.set_once(c, id, a["props"])

  defp execute("add", a, c, id),
    do: Enum.each(a["props"], fn {k, v} -> ServerClient.increment(c, id, k, v) end)

  defp execute("capture_error", a, c, id) do
    context = if is_map(a["context"]), do: a["context"], else: %{}
    opts = if Map.has_key?(a, "distinct_id"), do: [distinct_id: id], else: []

    ServerClient.capture_error(
      c,
      RuntimeError.exception(a["message"]),
      [context: context] ++ opts
    )
  end

  defp execute("ttl_days", a, _, _), do: Duckpanel.TTL.days(a["ttl"], a["time_ms"])
  defp execute(cmd, _, c, _) when cmd in ["flush", "await_flush"], do: ServerClient.flush(c)
  defp execute("shutdown", _, c, _), do: ServerClient.shutdown(c)

  defp execute("close", _, _, _) do
    if Process.whereis(ServerClient), do: ServerClient.shutdown(ServerClient)
  end

  defp execute(cmd, _, _, _), do: raise(ArgumentError, "unsupported command " <> cmd)
end

Duckpanel.ServerAdapter.run()
System.halt()
