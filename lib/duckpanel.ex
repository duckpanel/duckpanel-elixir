defmodule Duckpanel do
  @moduledoc "The duckpanel Elixir SDK."

  @version Mix.Project.config()[:version]

  @doc "The hosted ingest base URL used when endpoint is unset."
  def default_endpoint, do: "https://ingest.duckpanel.io"

  def sdk_name, do: "elixir"
  def version, do: @version

  def init(key, opts \\ []) do
    start_link(Keyword.merge(opts, project_key: key, name: __MODULE__))
  rescue
    _ -> warn(nil, "invalid options")
  end

  def start_link(opts) do
    logger = Keyword.get(opts, :logger)

    opts = Keyword.put(opts, :host_app, Duckpanel.Metadata.host_app())

    case DynamicSupervisor.start_child(Duckpanel.Supervisor, {Duckpanel.Client, opts}) do
      :ignore ->
        {:error, :invalid}

      {:ok, p} ->
        {:ok, p}

      {:error, {:already_started, p}} ->
        warn(logger, "already initialized")
        {:ok, p}

      _ ->
        warn(logger, "invalid client configuration")
    end
  catch
    _, _ -> warn(nil, "cannot start client")
  end

  def capture_error(error, stack), do: capture_error(__MODULE__, error, stack, %{})

  def capture_error(client, error, stack) when is_atom(client) or is_pid(client),
    do: capture_error(client, error, stack, %{})

  def capture_error(error, stack, context), do: capture_error(__MODULE__, error, stack, context)

  def capture_error(client, error, stack, context) do
    stack =
      if stack == [] do
        {:current_stacktrace, [_ | frames]} = Process.info(self(), :current_stacktrace)
        frames
      else
        stack
      end

    GenServer.call(
      client,
      {:capture, error, stack, context, System.system_time(:millisecond)},
      :infinity
    )
  catch
    _, _ -> warn(nil, "cannot capture error")
  end

  def time(name), do: time(__MODULE__, name)
  def time(client, name), do: submit(client, {:time, name, System.system_time(:millisecond)})

  def time_end(name), do: time_end(__MODULE__, name, %{})

  def time_end(client, name) when is_pid(client) or is_atom(client),
    do: time_end(client, name, %{})

  def time_end(name, props), do: time_end(__MODULE__, name, props)

  def time_end(client, name, props),
    do: submit(client, {:time_end, name, props, System.system_time(:millisecond)})

  @doc "Remembers an account for future events. Pass nil as the ID to forget it."
  def group(type, id), do: group(__MODULE__, type, id, nil)

  def group(client, type, id) when is_atom(client) or is_pid(client),
    do: group(client, type, id, nil)

  def group(type, id, props), do: group(__MODULE__, type, id, props)

  def group(client, type, id, props),
    do: submit(client, {:group, {type, id, props}, System.system_time(:millisecond)})

  def track(event), do: track(__MODULE__, event, %{}, [])

  def track(client, event) when is_pid(client) or is_atom(client),
    do: track(client, event, %{}, [])

  def track(event, props), do: track(__MODULE__, event, props, [])

  def track(client, event, props) when is_pid(client) or is_atom(client),
    do: track(client, event, props, [])

  def track(event, props, opts), do: track(__MODULE__, event, props, opts)

  def track(client, event, props, opts) do
    submit(client, {:track, event, props, opts, System.system_time(:millisecond)})
  end

  @dynamic_segment ~r/\A(?:[0-9]+|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|(?=.*[0-9])[0-9A-Fa-f]{12,}|(?=.*[0-9])[A-Za-z0-9_-]{16,})\z/

  @doc "Strips query strings and fragments and replaces ID-like path segments with *."
  def route_name(route) when is_binary(route) do
    case :binary.split(route, ["?", "#"]) do
      ["" | _] ->
        "/"

      [path | _] ->
        path
        |> String.split("/")
        |> Enum.map_join("/", &route_segment/1)
    end
  end

  def route_name(_), do: "/"

  defp route_segment(part), do: if(Regex.match?(@dynamic_segment, part), do: "*", else: part)

  for action <- [:screen, :identify, :register, :set_user_properties, :set_once] do
    def unquote(action)(value), do: unquote(action)(__MODULE__, value)

    def unquote(action)(client, value),
      do: submit(client, {unquote(action), value, System.system_time(:millisecond)})
  end

  def increment(name), do: increment(__MODULE__, name, 1)

  def increment(client, name) when is_atom(client) or is_pid(client),
    do: increment(client, name, 1)

  def increment(name, by), do: increment(__MODULE__, name, by)

  def increment(client, name, by),
    do: submit(client, {:increment, {name, by}, System.system_time(:millisecond)})

  for action <- [:reset, :opt_out, :opt_in, :opted_out?, :distinct_id] do
    def unquote(action)(client \\ __MODULE__) do
      GenServer.call(client, unquote(action))
    catch
      _, _ -> warn(nil, "invalid or missing client")
    end
  end

  defp submit(client, message) do
    if GenServer.whereis(client),
      do: GenServer.call(client, {:submit, message}, :infinity),
      else: warn(nil, "missing client")
  catch
    _, _ -> warn(nil, "invalid client")
  end

  def flush, do: flush(__MODULE__, 30_000)
  def flush(timeout) when is_integer(timeout), do: flush(__MODULE__, timeout)
  def flush(client), do: flush(client, 30_000)

  def flush(client, timeout) do
    GenServer.call(client, :flush, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    _, _ -> warn(nil, "cannot flush")
  end

  @doc false
  def warn(logger, message) do
    logger = logger || Application.get_env(:duckpanel, :logger)
    line = "duckpanel: " <> String.replace_prefix(message, "duckpanel: ", "")
    if is_function(logger, 1), do: logger.(line), else: IO.puts(:stderr, line)
    {:error, :invalid}
  catch
    _, _ -> {:error, :invalid}
  end
end
