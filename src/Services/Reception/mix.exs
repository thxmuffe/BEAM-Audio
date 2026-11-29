defmodule Reception.MixProject do
  use Mix.Project
  def project do
    [app: :reception, version: "0.2.0", elixir: "~> 1.19",
     build_path: "../../../builds/Reception/mix",
     deps_path: "../../../builds/Reception/deps",
     erlc_paths: ["erlang"], erlc_options: [:debug_info, :warnings_as_errors],
     deps: [{:phoenix, "1.8.17"}, {:plug_cowboy, "~> 2.8"},
            {:websock_adapter, "~> 0.5"}, {:jason, "~> 1.4"}, {:gun, "2.7.0"},
            {:cowlib, "~> 2.22"}]]
  end
  def application, do: [mod: {Reception.Application, []}, extra_applications: [:logger, :crypto]]
end
