defmodule Mix.Tasks.Bloccs.Run do
  @shortdoc "Compile and start a `.bloccs` network supervision tree"

  @moduledoc """
      mix bloccs.run path/to/network.bloccs [--message <json>] [--port <name>]

  Compiles the network, starts the supervisor, and (optionally) feeds a
  single JSON message into the named exposed input port (defaults to the
  first `[expose].in` entry, or the first port of the first node).

  Without `--message`, the task starts the tree and waits five seconds by default.
  """

  use Mix.Task

  alias Bloccs.{Parser, Validator, Compiler, Router, Producer, Trace}

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [message: :string, port: :string, wait: :integer, trace: :string]
      )

    Mix.Tasks.Bloccs.Intake.validate!(opts, rest)

    case rest do
      [] ->
        Mix.raise(
          "usage: mix bloccs.run <network.bloccs> [--message <json>] [--port <name>] [--wait <secs>]"
        )

      [path | _] ->
        Mix.Task.run("app.start")
        run_network(path, opts)
    end
  end

  defp run_network(path, opts) do
    network =
      with {:ok, n} <- Parser.parse_network(path), :ok <- Validator.validate_network(n) do
        n
      else
        {:error, issues} -> Mix.raise(Enum.map_join(issues, "\n", &"#{path}: #{&1.message}"))
      end

    sup_module = load!(network)
    _ = unless Process.whereis(sup_module), do: {:ok, _} = sup_module.start_link([])

    Mix.shell().info([:green, "✓ ", :reset, "network `#{network.id}` running"])
    print_exposed(network)

    case Keyword.get(opts, :message) do
      nil ->
        secs = Keyword.get(opts, :wait, 5)
        Mix.shell().info("  (waiting #{secs}s for messages; interrupt with ^C)")
        Process.sleep(secs * 1000)

      json ->
        feed_message(network, opts, json)
    end
  end

  defp print_exposed(network) do
    expose = network.expose

    if map_size(expose.in) > 0 do
      Mix.shell().info("  exposed inputs:")

      Enum.each(expose.in, fn {name, {node, port}} ->
        Mix.shell().info("    #{name}  → #{node}.#{port}")
      end)
    end

    if map_size(expose.out) > 0 do
      Mix.shell().info("  exposed outputs:")

      Enum.each(expose.out, fn {name, {node, port}} ->
        Mix.shell().info("    #{name}  ← #{node}.#{port}")
      end)
    end

    :ok
  end

  defp feed_message(network, opts, json) do
    payload =
      case Jason.decode(json) do
        {:ok, p} when is_map(p) -> p
        _ -> Mix.raise("--message must be a JSON object")
      end

    network_id = String.to_atom(network.id)
    {node, port} = Mix.Tasks.Bloccs.Intake.resolve(network, opts[:port])

    rec = if opts[:trace], do: Trace.record(network_id)

    case Producer.push(Router.producer_name(network_id, node, port), payload, %{}, 5000) do
      :ok -> :ok
      err -> Mix.raise("could not admit message: #{inspect(err)}")
    end

    Mix.shell().info("→ pushed message to #{node}.#{port}")
    Process.sleep(Keyword.get(opts, :wait, 2) * 1000)

    Mix.shell().info(
      "Observation window ended. Admission does not confirm downstream completion."
    )

    if rec do
      :ok = Trace.dump(Trace.stop(rec), network_id, opts[:trace])
      Mix.shell().info([:green, "✓ ", :reset, "wrote trace to #{opts[:trace]}"])
    end
  end

  defp load!(network) do
    mod = Compiler.Network.supervisor_module(network)
    result = if Process.whereis(mod), do: {:ok, mod}, else: Compiler.compile_and_load(network)

    case result do
      {:ok, sup} ->
        sup

      {:error, issues} ->
        Mix.raise(
          "cannot load network `#{network.id}`:\n" <>
            Enum.map_join(issues, "\n", &"  - #{&1.scope}: #{&1.message}")
        )
    end
  end
end
