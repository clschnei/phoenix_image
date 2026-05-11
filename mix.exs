defmodule PhoenixImage.MixProject do
  use Mix.Project

  def project do
    [
      app: :phoenix_image,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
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
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:image, "~> 0.63"},
      {:plug, "~> 1.19"},
      {:phoenix_live_view, "~> 1.0"},
      {:req, "~> 0.5.17"},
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
end
