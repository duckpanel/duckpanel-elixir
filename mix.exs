defmodule Duckpanel.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/duckpanel/duckpanel-elixir"

  def project do
    [
      app: :duckpanel,
      version: @version,
      elixir: ">= 1.17.0",
      description:
        "Elixir SDK for tracking events and reporting errors with Duckpanel device and server clients.",
      source_url: @source_url,
      homepage_url: @source_url,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
        files: ~w(lib mix.exs README.md LICENSE CHANGELOG.md .formatter.exs)
      ],
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]],
      deps: [
        {:ex_doc, "~> 0.38", only: :dev, runtime: false},
        {:credo, "~> 1.7", only: :dev, runtime: false},
        {:mix_audit, "~> 2.1", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [mod: {Duckpanel.Application, []}, extra_applications: [:inets, :ssl]]
end
