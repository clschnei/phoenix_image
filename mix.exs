defmodule PhoenixImage.MixProject do
  use Mix.Project

  @version "0.5.0"

  def project do
    [
      app: :phx_image,
      version: @version,
      description: "On-demand image optimization Plug and component for Phoenix.",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      package: package(),
      docs: docs(),
      dialyzer: [plt_add_apps: [:mix]]
    ]
  end

  def cli do
    [
      preferred_envs: [
        dialyzer: :dev,
        precommit: :test
      ]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {PhoenixImage.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:image, "~> 0.63"},
      {:plug, ">= 1.20.5 and < 2.0.0"},
      {:phoenix_live_view, "~> 1.0.22 or ~> 1.1.36 or >= 1.2.17 and < 2.0.0", optional: true},
      {:req, "~> 0.7.4"},
      {:finch, "~> 0.24"},
      # Finch accepts older Mint releases; 1.12.1 includes the TLS fix and trust-store follow-up.
      {:mint, ">= 1.12.1 and < 2.0.0"},
      # Mint's HPAX requirement still permits 1.1.0, which is affected by CVE-2026-144493.
      {:hpax, "~> 1.1.1"},
      {:telemetry, "~> 1.0"},
      {:bandit, "~> 1.10", only: [:dev, :test]},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.2", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      precommit: ["format --check-formatted", "test", "dialyzer"]
    ]
  end

  defp package do
    [
      name: "phx_image",
      # List library paths so maintainer tasks in lib/mix stay out of the package.
      files:
        ~w(lib/phoenix_image lib/phoenix_image.ex guides mix.exs README.md CHANGELOG.md LICENSE .formatter.exs),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => "https://github.com/clschnei/phoenix_image",
        "Documentation" => "https://hexdocs.pm/phx_image/",
        "Changelog" => "https://github.com/clschnei/phoenix_image/blob/main/CHANGELOG.md",
        "Issues" => "https://github.com/clschnei/phoenix_image/issues"
      },
      maintainers: ["clschnei"]
    ]
  end

  defp docs do
    release_tag = "v#{@version}"

    source_ref =
      if System.get_env("GITHUB_REF") == "refs/tags/#{release_tag}" do
        release_tag
      else
        System.get_env("GITHUB_SHA", release_tag)
      end

    [
      main: "readme",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guides/responsive-images.md",
        "guides/remote-images.md",
        "guides/resource-protection.md",
        "guides/caching.md",
        "guides/telemetry.md",
        "LICENSE"
      ],
      groups_for_extras: [
        Overview: ~r/^(README|CHANGELOG)\.md$/,
        Guides: ~r/^guides\//
      ],
      filter_modules: ~r/^Elixir\.PhoenixImage(\.|$)/,
      source_ref: source_ref,
      source_url: "https://github.com/clschnei/phoenix_image"
    ]
  end
end
