defmodule Duckpanel.Report do
  @moduledoc false
  alias Duckpanel.{Limiter, Wire}

  def prepare(s, error, stack, context, session)
      when is_list(stack) and is_non_struct_map(context) do
    opts = s.error_opts
    contract_1_3 = Map.get(s, :contract_1_3, false)

    report =
      %{
        "$error_type" => inspect(error.__struct__),
        "$error_message" => Exception.message(error),
        "$handled" => Map.get(s, :handled, true),
        "$fatal" => not Map.get(s, :handled, true),
        "$repeats" => 0,
        "$environment" => to_string(Keyword.get(opts, :environment, "production")),
        "$frames" => frames(stack, contract_1_3),
        "$trail" => s.trail
      }
      |> optional("$mechanism", if(contract_1_3, do: "exception"))
      |> optional("$context", context)
      |> optional("$release", opts[:release])
      |> optional("$debug_id", opts[:debug_id])
      |> optional("$update_id", opts[:update_id])
      |> cap()
      |> budget()

    hook = opts[:before_send] || (&Function.identity/1)

    case hook.(report) do
      nil -> {:drop, s.limits}
      false -> {:drop, s.limits}
      edited -> admit(s, cap(edited), session)
    end
  end

  defp optional(r, _, v) when v in [nil, "", %{}], do: r
  defp optional(r, k, v), do: Map.put(r, k, v)

  defp admit(s, r, session) do
    top = Enum.find(r["$frames"], %{}, & &1["in_app"])
    key = {r["$error_type"], r["$error_message"], Map.take(top, ~w(function file line))}

    case Limiter.admit(s.limits, key, System.monotonic_time(:millisecond)) do
      {:drop, limits} ->
        {:drop, limits}

      {:send, n, limits} ->
        props =
          s.auto
          |> optional("$session_id", session)
          |> Map.merge(r)
          |> Map.put("$repeats", n)
          |> budget()

        merged = Map.merge(s.super, props)
        {:send, if(fits?(merged), do: merged, else: props), limits}
    end
  end

  defp frames(stack, contract_1_3) do
    stack
    |> Enum.reject(fn entry ->
      elem(entry, 0) in [Duckpanel, Duckpanel.Client, Duckpanel.ServerClient, Duckpanel.Report]
    end)
    |> Enum.take(100)
    |> Enum.map(&frame(&1, contract_1_3))
  end

  defp frame({m, f, args, loc}, contract_1_3) do
    file = to_string(loc[:file] || "")
    arity = if is_list(args), do: length(args), else: args

    %{
      "function" => Exception.format_mfa(m, f, arity),
      "file" => file,
      "in_app" =>
        file != "" and not String.starts_with?(file, ["deps/", "lib/elixir/", "lib/stdlib/"])
    }
    |> position(loc, contract_1_3)
  end

  defp frame({fun, args, loc}, contract_1_3) when is_function(fun),
    do:
      frame(
        {Function.info(fun, :module) |> elem(1), Function.info(fun, :name) |> elem(1), args, loc},
        contract_1_3
      )

  defp frame({m, f, a}, contract_1_3), do: frame({m, f, a, []}, contract_1_3)

  defp position(frame, loc, true) do
    case loc[:line] do
      line when is_integer(line) and line >= 1 -> Map.put(frame, "line", line)
      _ -> frame
    end
  end

  defp position(frame, loc, false) do
    Map.merge(frame, %{"line" => loc[:line] || 0, "column" => max((loc[:column] || 1) - 1, 0)})
  end

  defp cap(r) do
    true = is_non_struct_map(Map.get(r, "$context", %{}))

    r
    |> fields(~w($error_type $release $debug_id $update_id $environment), 1024)
    |> Map.update!("$error_message", &cut(&1, 8192))
    |> Map.update!("$frames", fn fs ->
      fs |> Enum.take(100) |> Enum.map(&fields(&1, ~w(function file), 1024))
    end)
    |> Map.update!("$trail", fn cs ->
      cs |> Enum.take(-100) |> Enum.filter(&(size(&1) <= 2048))
    end)
  end

  defp fields(map, keys, n) do
    Enum.reduce(keys, map, fn k, acc ->
      if Map.has_key?(acc, k), do: Map.update!(acc, k, &cut(&1, n)), else: acc
    end)
  end

  defp cut(str, n) when byte_size(str) <= n, do: str

  defp cut(str, n) do
    case :unicode.characters_to_binary(binary_part(str, 0, n)) do
      {:incomplete, prefix, _} -> prefix
      text when is_binary(text) -> text
    end
  end

  defp size(r), do: byte_size(Wire.encode(r))
  defp fits?(r), do: map_size(r) <= 255 and size(r) <= 65_536

  defp budget(r) do
    cond do
      fits?(r) -> r
      size(r["$context"]) > 65_536 -> budget(Map.delete(r, "$context"))
      true -> trim(r)
    end
  end

  defp trim(%{"$trail" => [_ | rest]} = r), do: budget(%{r | "$trail" => rest})

  defp trim(%{"$frames" => [_ | _] = frames} = r),
    do: budget(%{r | "$frames" => Enum.drop(frames, -1)})

  defp trim(%{"$context" => _} = r), do: budget(Map.delete(r, "$context"))
  defp trim(_), do: raise(ArgumentError)
end
