defmodule PayzumConformance.MixProject do
  use Mix.Project

  def project do
    [
      app: :payzum_conformance,
      version: "0.1.0",
      elixir: "~> 1.15",
      deps: [{:payzum, path: "../../../payzum-elixir"}]
    ]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl, :crypto]]
end
