defmodule Duckpanel.Adapter do
  @moduledoc false
  @options ~w(flush_at max_queued_events opt_out_by_default ttl capture_errors environment release app_version debug_id update_id)a

  def run do
    Application.put_env(:duckpanel, :logger, fn line -> write(%{warning: line}) end)

    write(%{
      hello: %{
        sdk: Duckpanel.sdk_name(),
        version: Duckpanel.version(),
        contract: "1.2",
        capabilities:
          ~w(storage sync_storage gzip exceptions instances await_flush device_info dev_environment),
        skips: %{
          "C-PLAT-5" => "The standalone adapter has no host application version.",
          "C-PLAT-8" => "The headless core receives no shell lifecycle notifications.",
          "C-PLAT-9" => "There is no browser page lifecycle.",
          "C-PLAT-11" => "The core supports manual capture only.",
          "C-PLAT-12" => "The core has no console hook."
        }
      }
    })

    for line <- IO.stream(:stdio, :line) do
      %{"id" => id, "cmd" => cmd} = args = :json.decode(line)
      reply(id, cmd, args)
      if cmd == "close", do: System.halt()
    end
  end

  defp write(message), do: IO.puts(IO.iodata_to_binary(:json.encode(message)))

  defp reply(id, cmd, args) do
    result = execute(cmd, args)
    value = if cmd in ["has_opted_out", "ttl_days", "endpoint"], do: result, else: :null
    write(%{id: id, ok: true, value: value})
  rescue
    e -> write(%{id: id, ok: false, error: Exception.message(e)})
  end

  defp options(args) do
    opts = Map.get(args, "options", %{})

    keys = [
      {"flush_interval_ms", :flush_interval} | Enum.map(@options, &{Atom.to_string(&1), &1})
    ]

    for {key, name} <- keys, Map.has_key?(opts, key), do: {name, opts[key]}
  end

  defp endpoint(%{"endpoint" => :null}), do: nil
  defp endpoint(args), do: args["endpoint"]

  defp execute("endpoint", a), do: Duckpanel.Endpoint.resolve(endpoint(a)) || :null

  defp execute("init", a) do
    Duckpanel.init(
      a["key"],
      options(a) ++
        [
          endpoint: endpoint(a["options"] || %{}),
          storage_directory: System.get_env("DUCKPANEL_CONFORMANCE_STATE_DIR")
        ]
    )
  end

  defp execute("track", a),
    do: Duckpanel.track(Duckpanel, a["event"], Map.get(a, "props", %{}), options(a))

  defp execute("identify", a), do: Duckpanel.identify(a["user_id"])
  defp execute("set", a), do: Duckpanel.set_user_properties(a["props"])
  defp execute("set_once", a), do: Duckpanel.set_once(a["props"])
  defp execute("add", a), do: Enum.each(a["props"], fn {k, v} -> Duckpanel.increment(k, v) end)
  defp execute("register", a), do: Duckpanel.register(a["props"])
  defp execute("reset", _), do: Duckpanel.reset()
  defp execute("opt_out", _), do: Duckpanel.opt_out()
  defp execute("opt_in", _), do: Duckpanel.opt_in()
  defp execute("has_opted_out", _), do: Duckpanel.opted_out?()

  defp execute("capture_error", a),
    do:
      Duckpanel.capture_error(
        RuntimeError.exception(a["message"]),
        [],
        Map.get(a, "context", %{})
      )

  defp execute("ttl_days", a), do: Duckpanel.TTL.days(a["ttl"], a["time_ms"])
  defp execute(cmd, _) when cmd in ["flush", "await_flush", "background"], do: Duckpanel.flush()

  defp execute("close", _) do
    if pid = Process.whereis(Duckpanel), do: GenServer.stop(pid)
  end

  defp execute(cmd, _), do: raise(ArgumentError, "unknown command " <> cmd)
end

Duckpanel.Adapter.run()
System.halt()
