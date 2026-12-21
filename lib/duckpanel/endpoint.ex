defmodule Duckpanel.Endpoint do
  @moduledoc false

  def resolve(value \\ nil, logger \\ nil)
  def resolve(nil, _), do: Duckpanel.default_endpoint()

  def resolve(value, logger) when is_binary(value) do
    cond do
      not String.valid?(value) -> refuse(logger)
      String.trim(value) == "" -> Duckpanel.default_endpoint()
      valid?(value) -> String.trim_trailing(value, "/")
      true -> refuse(logger)
    end
  end

  def resolve(_, logger), do: refuse(logger)

  defp valid?(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host, query: nil, fragment: nil, port: port}} ->
        scheme in ["http", "https"] and host not in [nil, ""] and port in 0..65_535

      _ ->
        false
    end
  end

  defp refuse(logger) do
    Duckpanel.warn(
      logger,
      "invalid endpoint; expected an http(s) base URL without query or fragment"
    )

    nil
  end
end
