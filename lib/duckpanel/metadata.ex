defmodule Duckpanel.Metadata do
  @moduledoc false

  def automatic(opts) do
    os = platform()

    release =
      case :os.version() do
        {a, b, c} -> "#{a}.#{b}.#{c}"
        other -> to_string(other)
      end

    lang = Enum.find_value(~w(LC_ALL LC_MESSAGES LANG), &System.get_env/1)

    %{
      "$os" => os,
      "$platform" => os,
      "$os_version" => release,
      "$locale" => locale(lang),
      "$app_version" => opts[:app_version] || version(opts[:host_app])
    }
    |> valid_strings()
  end

  def release(opts) do
    environment =
      case opts[:environment] do
        value when value in [:production, "production"] -> nil
        value when is_atom(value) or is_binary(value) -> to_string(value)
        _ -> nil
      end

    %{
      "$release" => opts[:release],
      "$update_id" => opts[:update_id],
      "$environment" => environment
    }
    |> valid_strings()
  end

  defp valid_strings(props) do
    Map.reject(props, fn {_, v} -> not is_binary(v) or v == "" or not String.valid?(v) end)
  end

  defp platform do
    case :os.type() do
      {:unix, :darwin} -> "macos"
      {:unix, :linux} -> "linux"
      {:win32, _} -> "windows"
      _ -> "elixir"
    end
  end

  def locale(nil), do: nil

  def locale(value) do
    tag = value |> String.split([".", "@"]) |> hd() |> String.replace("_", "-")
    if Regex.match?(~r/^[A-Za-z]{2,3}(-[A-Za-z]{4})?(-([A-Za-z]{2}|[0-9]{3}))?$/, tag), do: tag
  end

  def host_app do
    case :application.get_application() do
      {:ok, app} ->
        app

      :undefined ->
        if Code.ensure_loaded?(Mix.Project) && Process.whereis(Mix.ProjectStack),
          do: Mix.Project.config()[:app]
    end
  end

  def version(app) when app in [nil, :duckpanel], do: nil

  def version(app) do
    if vsn = Application.spec(app, :vsn), do: to_string(vsn)
  end
end
