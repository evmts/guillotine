defmodule CKZG.Port4441.MixProject do
  use Mix.Project

  # The unmodified binding is compiled next to the experiment, from the vendored tree or from CKZG_DIR.
  @ckzg Path.expand(System.get_env("CKZG_DIR") || "../../lib/voltaire/lib/c-kzg-4844", __DIR__)

  def project do
    [
      # The stock module looks for its NIF in the priv directory of :ckzg.
      app: :ckzg,
      version: "0.0.0-port4441",
      elixir: "~> 1.18",
      compilers: [:native] ++ Mix.compilers(),
      aliases: ["compile.native": &native/1],
      elixirc_paths: ["lib", Path.join(@ckzg, "bindings/elixir/lib")],
      deps: []
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp native(_) do
    priv = Path.join(Mix.Project.app_path(), "priv")
    include = Path.join([:code.root_dir(), "usr", "include"])

    {_, 0} =
      System.cmd("make", ["CKZG_DIR=#{@ckzg}", "PRIV=#{priv}", "ERTS_INCLUDE=#{include}"],
        cd: __DIR__,
        into: IO.stream()
      )

    :ok
  end
end
