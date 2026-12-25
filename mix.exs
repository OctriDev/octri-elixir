defmodule Octri.MixProject do
  use Mix.Project

  @version "1.0.0"
  @source_url "https://github.com/octridev/octri-elixir"

  def project do
    [
      app: :octri,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Octri",
      description:
        "Error and performance monitoring for Elixir. Reports exceptions with source context, " <>
          "application events and request spans to Octri, with credentials and personal data redacted.",
      source_url: @source_url,
      homepage_url: "https://octri.dev/monitoring",
      package: package(),
      docs: docs(),
      dialyzer: [
        plt_add_apps: [:ecto, :plug, :telemetry],
        flags: [:error_handling, :unmatched_returns, :extra_return, :missing_return]
      ]
    ]
  end

  def application do
    [
      mod: {Octri.Application, []},
      extra_applications: [:logger, :inets, :ssl, :public_key]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:plug, "~> 1.14", optional: true},
      {:telemetry, "~> 1.0", optional: true},

      # Real libraries, so the integrations are tested against the events and
      # exceptions they produce rather than against a description of them.
      {:bandit, "~> 1.5", only: :test},
      {:ecto_sqlite3, "~> 0.17", only: [:dev, :test]},
      {:finch, "~> 0.19", only: :test},
      {:phoenix, "~> 1.7", only: :test},
      {:redix, "~> 1.5", only: :test},

      # Tooling
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md",
        "Octri" => "https://octri.dev/monitoring"
      },
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      source_ref: "v" <> @version,
      groups_for_docs: [
        Setup: &(&1[:group] == :setup),
        Reporting: &(&1[:group] == :reporting),
        Tracing: &(&1[:group] == :tracing),
        Instrumentation: &(&1[:group] == :instrumentation),
        Redaction: &(&1[:group] == :redaction),
        Delivery: &(&1[:group] == :delivery)
      ]
    ]
  end
end
