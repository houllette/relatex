defmodule Relatex.MixProject do
  use Mix.Project

  @source "https://github.com/houllette/relatex"

  def project do
    [
      app: :relatex,
      version: "0.2.0",
      elixir: "~> 1.20",
      description: "Embedded Relate graph databases for Elixir/OTP applications",
      source_url: @source,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source},
        files:
          ~w(lib c_src scripts/build-native.sh Makefile mix.exs README.md LICENSE docs/api/elixir examples/lemieux_memory.exs)
      ],
      docs: [
        main: "readme",
        extras: ["README.md", "docs/api/elixir/description.md", "docs/api/elixir/spec.md"]
      ],
      compilers: [:elixir_make] ++ Mix.compilers(),
      make_clean: ["clean"],
      deps: deps(),
      aliases: aliases(),
      dialyzer: [plt_file: {:no_warn, "priv/plts/dialyzer.plt"}, plt_add_apps: [:ex_unit, :mix]],
      usage_rules: [file: "AGENTS.md", usage_rules: {:all, link: :markdown}]
    ]
  end

  def cli, do: [preferred_envs: [precommit: :test]]

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:elixir_make, "~> 0.10.0", runtime: false},
      {:tidewave, "~> 0.8", only: :dev},
      {:bandit, "~> 1.0", only: :dev},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.2", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      tidewave:
        "run -e '{:ok, _} = Bandit.start_link(plug: Tidewave, ip: {127, 0, 0, 1}, port: 4027); Process.sleep(:infinity)'",
      precommit: [
        "deps.unlock --check-unused",
        "hex.audit",
        "deps.audit",
        "compile --warnings-as-errors",
        "format",
        "credo --strict",
        "usage_rules.sync --yes",
        "xref graph --label compile-connected --fail-above 0",
        "docs --warnings-as-errors",
        "test --warnings-as-errors",
        "run docs/api/elixir/examples/observations.exs"
      ]
    ]
  end
end
