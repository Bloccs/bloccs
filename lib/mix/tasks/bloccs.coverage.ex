defmodule Mix.Tasks.Bloccs.Coverage do
  @shortdoc "Report structural coverage for a network"

  @moduledoc """
      mix bloccs.coverage <network.bloccs> [--message <json>] [--trace <file>] [--port <name>] [--wait <secs>]

  Reports structural coverage — every in-port, out-port, and edge — against a
  *reached* set:

    * `--message <json>` runs the network live, feeds one message into the
      exposed intake port, records a trace, and reports what was reached.
    * `--trace <file>` loads a previously recorded `.bloccs-trace` and reports
      against it.
    * with neither, reports the pure structural enumeration (0 reached).
  """

  use Mix.Task

  alias Bloccs.{Compiler, Coverage, Parser, Producer, Router, Trace, Validator}

  @impl Mix.Task
  def run([]), do: Mix.raise("usage: mix bloccs.coverage <network.bloccs> [--message <json>]")

  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [message: :string, trace: :string, port: :string, wait: :integer]
      )

    Mix.Tasks.Bloccs.Intake.validate!(opts, rest)
    path = List.first(rest) || Mix.raise("missing network path")
    {:ok, _} = Application.ensure_all_started(:bloccs)

    with {:ok, network} <- Parser.parse_network(path),
         :ok <- Validator.validate_network(network) do
      reached = reached_for(network, opts)
      report = Coverage.report(network, reached)
      Mix.shell().info(Coverage.render(network, report))
    else
      {:error, errs} ->
        Enum.each(errs, &Mix.shell().error("#{path}: #{&1.message}"))
        exit({:shutdown, 1})
    end
  end

  defp reached_for(network, opts) do
    cond do
      Keyword.has_key?(opts, :trace) ->
        file = opts[:trace]

        case Trace.load(file) do
          {:ok, events} -> Trace.reached(events)
          {:error, reason} -> Mix.raise("could not load trace #{file}: #{inspect(reason)}")
        end

      Keyword.has_key?(opts, :message) ->
        reached_from_live_run(network, opts[:message], opts)

      true ->
        []
    end
  end

  defp reached_from_live_run(network, json, opts) do
    payload =
      case Jason.decode(json) do
        {:ok, p} when is_map(p) -> p
        _ -> Mix.raise("--message must be a JSON object")
      end

    Mix.Task.run("app.start")
    sup = load!(network)
    _ = unless Process.whereis(sup), do: {:ok, _} = sup.start_link([])

    network_id = String.to_atom(network.id)
    rec = Trace.record(network_id)

    {node, port} = Mix.Tasks.Bloccs.Intake.resolve(network, opts[:port])

    case Producer.push(Router.producer_name(network_id, node, port), payload, %{}, 5000) do
      :ok -> :ok
      err -> Mix.raise("could not admit message: #{inspect(err)}")
    end

    Process.sleep(Keyword.get(opts, :wait, 2) * 1000)
    Trace.reached(Trace.stop(rec))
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
