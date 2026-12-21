defmodule Duckpanel.Wire do
  @moduledoc false

  def path(key), do: "/v1/batch?key=" <> URI.encode_www_form(key)

  def event(name, time, id, props, ttl_days) do
    event = %{"event" => name, "time" => time, "distinct_id" => id, "props" => props}
    if is_nil(ttl_days), do: event, else: Map.put(event, "ttl_days", ttl_days)
  end

  def batch(id, events, dropped) do
    sdk = %{"name" => Duckpanel.sdk_name(), "version" => Duckpanel.version()}
    sdk = if dropped > 0, do: Map.put(sdk, "dropped", dropped), else: sdk
    %{"batch_id" => id, "sdk" => sdk, "events" => events}
  end

  def encode(value), do: value |> :json.encode(&encode_value/2) |> IO.iodata_to_binary()

  defp encode_value(nil, _encoder), do: "null"
  defp encode_value(value, encoder), do: :json.encode_value(value, encoder)
end
