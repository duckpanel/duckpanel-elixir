defmodule Duckpanel.Validation do
  @moduledoc false
  alias Duckpanel.Wire

  def group_type?(type), do: is_binary(type) and Regex.match?(~r/\A[a-z0-9_]{1,40}\z/, type)

  def group_id?(id),
    do: is_binary(id) and id != "" and String.valid?(id) and length(String.codepoints(id)) <= 255

  def groups?(groups) when is_non_struct_map(groups) and map_size(groups) <= 5 do
    Enum.all?(groups, fn {type, id} ->
      key?(type) and group_type?(to_string(type)) and group_id?(id)
    end)
  end

  def groups?(_), do: false

  def group_props?(props), do: is_nil(props) or track("$group_set", props) == :ok

  def reserved?(name),
    do:
      name in ~w($error $timing $app_start $screen_load $web_vitals $hang $frame_stats $network_stats $group_set)

  @reserved_props ~w($session_start $groups $referrer_host $utm_source $utm_medium $utm_campaign $utm_term $utm_content)

  def drop_reserved(props, logger) when is_non_struct_map(props) do
    Map.reject(props, fn {key, _} ->
      if (is_binary(key) or is_atom(key)) and to_string(key) in @reserved_props do
        Duckpanel.warn(logger, "#{key} is reserved, dropped")
        true
      else
        false
      end
    end)
  end

  def drop_reserved(props, _logger), do: props

  def track("$error", _), do: {:error, "duckpanel: $error is reserved for error capture"}

  def track(name, props) do
    cond do
      not is_binary(name) or not String.valid?(name) or
          length(String.codepoints(name)) not in 1..255 ->
        {:error, "duckpanel: event name must contain 1 to 255 characters"}

      not is_map(props) or is_struct(props) ->
        {:error, "duckpanel: properties must be an object"}

      map_size(props) > 255 ->
        {:error, "duckpanel: more than 255 properties"}

      true ->
        Enum.reduce_while(props, :ok, &property/2)
    end
  rescue
    _ -> {:error, "duckpanel: properties cannot be encoded as JSON"}
  end

  defp property({key, value}, :ok) do
    cond do
      not key?(key) or not valid?(value, 3) ->
        {:halt, {:error, "duckpanel: invalid JSON property or depth exceeds 3"}}

      byte_size(Wire.encode(value)) > 8192 ->
        {:halt, {:error, "duckpanel: property value exceeds 8192 bytes"}}

      true ->
        {:cont, :ok}
    end
  end

  defp key?(key), do: is_atom(key) or (is_binary(key) and String.valid?(key))

  defp valid?(value, depth) when depth > 0 and is_list(value),
    do: Enum.all?(value, &valid?(&1, depth - 1))

  defp valid?(value, depth) when depth > 0 and is_non_struct_map(value),
    do: Enum.all?(value, fn {k, v} -> key?(k) and valid?(v, depth - 1) end)

  defp valid?(value, _),
    do: is_number(value) or is_binary(value) or value in [nil, :null, true, false]
end
