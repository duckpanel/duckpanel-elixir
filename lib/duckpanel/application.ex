defmodule Duckpanel.Application do
  @moduledoc false
  use Application

  def start(_, _) do
    DynamicSupervisor.start_link(strategy: :one_for_one, name: Duckpanel.Supervisor)
  end
end
