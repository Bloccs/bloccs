defmodule Mix.Tasks.Compile.Bloccs do
  @moduledoc """
  Compile networks after Elixir and before the app compiler. Set
  `:bloccs_networks` in mix.exs to a list of paths to override the default
  `networks/*.bloccs`. Generated BEAMs are included in OTP releases.
  """
  use Mix.Task.Compiler
  alias Bloccs.{Compiler, Parser, Validator}

  @impl true
  def manifests, do: [Path.join(Mix.Project.manifest_path(), "compile.bloccs")]

  @impl true
  def clean do
    Enum.each(previous(), &remove/1)
    remove(hd(manifests()))
    :ok
  end

  @impl true
  def run(_) do
    files = Mix.Project.config()[:bloccs_networks] || Path.wildcard("networks/*.bloccs")

    networks =
      for file <- files do
        with {:ok, n} <- Parser.parse_network(file),
             :ok <- Validator.validate_network(n),
             :ok <- Compiler.check_embedded_manifests(n) do
          n
        else
          {:error, issues} -> Mix.raise(Enum.map_join(issues, "\n", &"#{file}: #{&1.message}"))
        end
      end

    supervisors = Enum.map(networks, &Compiler.Network.supervisor_module/1)

    if Enum.uniq(supervisors) != supervisors,
      do: Mix.raise("duplicate generated network supervisor")

    sources =
      Enum.flat_map(networks, fn n ->
        {:ok, output} = Compiler.compile(n)
        output.files
      end)

    digest =
      [System.version(), System.otp_release(), Enum.map(sources, &{&1, File.read!(&1)})]
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16()

    old = previous()

    if current?(digest, old) and length(old) == length(sources) do
      {:noop, []}
    else
      build(sources, old, digest)
    end
  end

  defp current?(digest, paths) do
    case File.read(hd(manifests())) do
      {:ok, text} ->
        String.starts_with?(text, digest <> "\n") and Enum.all?(paths, &File.regular?/1)

      _ ->
        false
    end
  end

  defp build(sources, old, digest) do
    beams =
      for source <- sources, {mod, bin} <- Code.compile_file(source) do
        path = Path.join(Mix.Project.compile_path(), Atom.to_string(mod) <> ".beam")
        if File.read(path) != {:ok, bin}, do: File.write!(path, bin)
        path
      end

    Enum.each(old -- beams, &remove/1)
    File.mkdir_p!(Mix.Project.manifest_path())
    File.write!(hd(manifests()), digest <> "\n" <> Enum.map_join(beams, "\n", &Path.basename/1))
    {:ok, []}
  end

  defp remove(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> Mix.raise("cannot clean #{path}: #{reason}")
    end
  end

  defp previous do
    case File.read(hd(manifests())) do
      {:ok, text} ->
        for name <- String.split(text, "\n"),
            String.starts_with?(name, "Elixir.Bloccs.Compiled."),
            Path.basename(name) == name,
            do: Path.join(Mix.Project.compile_path(), name)

      _ ->
        []
    end
  end
end
