defmodule Duckpanel.CrashHook do
  @moduledoc false
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def subscribe do
    DynamicSupervisor.start_child(Duckpanel.Supervisor, __MODULE__)
    GenServer.call(__MODULE__, {:subscribe, self()})
  end

  def unsubscribe do
    GenServer.cast(__MODULE__, {:unsubscribe, self()})
  end

  @impl true
  def init(_), do: {:ok, %{}}
  @impl true
  def handle_call({:subscribe, pid}, _, clients) do
    if clients == %{}, do: :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, self()})
    {:reply, :ok, Map.put(clients, pid, Process.monitor(pid))}
  end

  @impl true
  def handle_cast({:unsubscribe, pid}, clients), do: remove(clients, pid)
  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, clients), do: remove(clients, pid)

  def handle_info({:crash, _, _} = msg, clients) do
    Enum.each(Map.keys(clients), &send(&1, msg))
    {:noreply, clients}
  end

  defp remove(clients, pid) do
    {ref, clients} = Map.pop(clients, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    if clients == %{}, do: :logger.remove_primary_filter(__MODULE__)
    {:noreply, clients}
  end

  # Observe OTP reports without swallowing or modifying the original log event.
  def filter(
        %{
          msg:
            {:report,
             %{label: {Task.Supervisor, :terminating}, report: %{reason: {error, stack}}}}
        },
        hook
      )
      when is_list(stack), do: notify(hook, error, stack)

  def filter(%{meta: %{error_logger: %{emulator: true}}, msg: {_, [pid, {error, stack}]}}, hook)
      when is_pid(pid) and is_list(stack),
      do: notify(hook, error, stack)

  def filter(%{msg: {:report, %{label: {:proc_lib, :crash}, report: [info | _]}}}, hook) do
    case info[:error_info] do
      {:error, error, stack} -> notify(hook, error, stack)
      _ -> :ignore
    end
  end

  def filter(_, _), do: :ignore

  defp notify(hook, error, stack) do
    send(hook, {:crash, Exception.normalize(:error, error, stack), stack})
    :ignore
  end
end
