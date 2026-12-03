defmodule MuroPlug.MixProject do
  use Mix.Project

  def project do
    [
      app: :muro_plug,
      version: "0.2.0",
      elixir: "~> 1.20",
      compilers: Mix.compilers() ++ [:muro_step],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # test_helper.exs loads the HTTP/2 test clients and app.
      test_ignore_filters: [
        &String.ends_with?(&1, "test_helper.exs"),
        &String.ends_with?(&1, "h2_clients.exs"),
        &String.ends_with?(&1, "h2_app.exs")
      ],
      description:
        "A Plug and Phoenix adapter for an Elixir-emitted muro-http server on Thousand Island.",
      source_url: "https://github.com/murolang/muro_plug",
      homepage_url: "https://github.com/murolang/muro_plug",
      docs: docs(),
      package: package()
    ]
  end

  def application do
    [
      extra_applications: [:logger] ++ test_apps(Mix.env())
    ]
  end

  # The Plug and Phoenix tests drive the server with :httpc too.
  defp test_apps(:test), do: [:inets]
  defp test_apps(_), do: []

  defp deps do
    [
      {:muro, "~> 0.22.72"},
      {:thousand_island, "~> 1.0"},
      {:plug, "~> 1.16"},
      {:websock, "~> 0.5"},
      {:phoenix, "~> 1.8", only: :test},
      {:websock_adapter, "~> 0.5", only: :test},
      {:mint, "~> 1.6", only: :test},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "BENCH.md"],
      source_url: "https://github.com/murolang/muro_plug"
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => "https://github.com/murolang/muro_plug",
        "muro-http" => "https://github.com/murolang/muro-http"
      },
      files:
        ~w(lib priv/muro mix.exs muro.exs README.md CHANGELOG.md BENCH.md LICENSE .formatter.exs)
    ]
  end
end

# OTP inlines a local call only when the module lists that function in
# `@compile {:inline, ...}`. Inlining is off by default, and the emitter
# writes no such attribute. `lib/muro_plug/step.ex` must stay the bytes
# `mix muro.gen` writes. Listing a function still leaves its export, so
# `Step.scanCL/1` and the other helpers stay callable from outside the
# module. This compiler loads that source, inlines only the word-sized
# predicates, and replaces the beam. The book still makes every HTTP
# decision.
defmodule Mix.Tasks.Compile.MuroStep do
  use Mix.Task.Compiler

  @manifest ".muro_step_inline"

  @inline [
    u8eq: 2,
    u8lt: 2,
    u64eq: 2,
    u64lt: 2,
    u64le: 2,
    u64nil: 1,
    gt16384: 1,
    muro__not: 1,
    muro__and: 2,
    muro__or: 2,
    has: 2,
    byteIndex: 2,
    scanPh: 1,
    scanFl: 1,
    scanCL: 1,
    scanAS: 1,
    scanAL: 1,
    scanI: 1,
    scanLS: 1,
    scanMark: 1,
    scanWh: 1
  ]

  @impl true
  def run(args) do
    src = src_path()
    beam = beam_path()

    cond do
      "--force" not in args and fresh?(src, beam) ->
        :noop

      true ->
        compile(src, beam)
    end
  end

  @doc false
  def inline, do: @inline

  @impl true
  def manifests, do: [manifest()]

  @impl true
  def clean, do: File.rm(manifest())

  defp compile(src, beam) do
    # compile_string reloads the beam the Elixir compiler just wrote.
    # Ignore that conflict for this call only; the book source is unchanged.
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      :code.delete(MuroPlug.Step)
      :code.purge(MuroPlug.Step)

      [{MuroPlug.Step, bin}] =
        Code.compile_string(patched(File.read!(src)), src)

      File.write!(beam, bin)
      File.write!(manifest(), stamp(File.read!(src), bin))
      :ok
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  defp fresh?(src, beam) do
    File.regular?(beam) and File.regular?(manifest()) and
      File.read!(manifest()) == stamp(File.read!(src), File.read!(beam))
  end

  defp stamp(src, beam_bin) do
    :crypto.hash(:sha256, [src, :erlang.term_to_binary(@inline), beam_bin])
    |> Base.encode16(case: :lower)
  end

  defp patched(src) do
    needle = "defmodule MuroPlug.Step do\n"

    case length(:binary.matches(src, needle)) do
      1 ->
        String.replace(
          src,
          needle,
          needle <> "@compile {:inline, " <> inspect(@inline) <> "}\n"
        )

      count ->
        Mix.raise("""
        muro_step expected exactly one `defmodule MuroPlug.Step do` line in
        #{src_path()}, found #{count}. Refusing to compile without the inline attribute.
        """)
    end
  end

  defp src_path, do: Path.join(__DIR__, "lib/muro_plug/step.ex")

  defp beam_path, do: Path.join(Mix.Project.compile_path(), "Elixir.MuroPlug.Step.beam")

  defp manifest, do: Path.join(Mix.Project.app_path(), @manifest)
end
