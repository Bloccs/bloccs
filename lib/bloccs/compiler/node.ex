defmodule Bloccs.Compiler.Node do
  @moduledoc """
  Emits Broadway pipeline source file(s) for a single network node.

  A plain node compiles to **one** pipeline. A `[join]` node compiles to **one
  pipeline per in-port** — each its own producer, funneling arrivals into the
  shared `Bloccs.Join` correlation buffer (Broadway has a single producer stage,
  so distinct typed inputs can't share one pipeline).

  Produces real `.ex` source on disk (not in-memory `Module.create/3`) so stack
  traces point at debuggable file paths and generated output is PR-reviewable —
  the "legible IR" thesis applied to compilation.
  """

  alias Bloccs.Manifest.{Network, NetworkNode, Node}

  @doc """
  Compile one node into its pipeline source file(s). Returns the written paths
  (a single path for a plain node, one per in-port for a join).
  """
  @spec compile(NetworkNode.t(), Network.t(), Path.t()) :: [Path.t()]
  def compile(%NetworkNode{} = nn, %Network{} = network, dest_dir) do
    for {filename, source} <- render_all(nn, network) do
      path = Bloccs.Compiler.safe_path!(Path.join(dest_dir, "nodes"), filename)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
      path
    end
  end

  @doc """
  The pipeline module(s) a node boots — one for a plain node, one per in-port for
  a join. Used by the network supervisor to list children.
  """
  @spec pipeline_modules(Network.t(), NetworkNode.t()) :: [module()]
  def pipeline_modules(%Network{} = network, %NetworkNode{manifest: %Node{join: nil}} = nn),
    do: [module_name(network, nn)]

  def pipeline_modules(%Network{} = network, %NetworkNode{manifest: manifest} = nn),
    do: for({port, _} <- manifest.ports_in, do: port_module_name(network, nn, port))

  @doc "Module name of the (single) compiled pipeline for a plain node."
  @spec module_name(Network.t(), NetworkNode.t()) :: module()
  def module_name(%Network{id: nid}, %NetworkNode{local_id: lid}) do
    Module.concat([Bloccs.Compiled, Macro.camelize(nid), Macro.camelize(to_string(lid))])
  end

  @doc "Module name of a join node's per-in-port pipeline."
  @spec port_module_name(Network.t(), NetworkNode.t(), atom()) :: module()
  def port_module_name(%Network{id: nid}, %NetworkNode{local_id: lid}, port) do
    Module.concat([
      Bloccs.Compiled,
      Macro.camelize(nid),
      Macro.camelize(to_string(lid)),
      Macro.camelize(to_string(port))
    ])
  end

  # ---------------- rendering ----------------

  @doc false
  def filenames(%NetworkNode{manifest: %Node{join: nil}} = nn), do: ["#{nn.local_id}.ex"]
  def filenames(nn), do: for({port, _} <- nn.manifest.ports_in, do: "#{nn.local_id}__#{port}.ex")

  defp render_all(%NetworkNode{manifest: %Node{join: nil}} = nn, network) do
    [{"#{nn.local_id}.ex", render_simple(nn, network)}]
  end

  defp render_all(%NetworkNode{manifest: manifest} = nn, network) do
    for {port, port_def} <- manifest.ports_in do
      {"#{nn.local_id}__#{port}.ex", render_join_port(nn, network, port, port_def)}
    end
  end

  defp render_simple(%NetworkNode{manifest: manifest} = nn, %Network{} = network) do
    [{in_port, in_port_def}] = port_list(manifest.ports_in)
    batch = manifest.batch

    handle_message_call =
      if batch,
        do: "Bloccs.Runtime.batch_message(msg, config())",
        else: "Bloccs.Runtime.process(msg, config())"

    render_pipeline(%{
      network: network,
      nn: nn,
      module: module_name(network, nn),
      pipeline_name: Bloccs.Router.pipeline_name(net_atom(network), nn.local_id),
      producer_name: Bloccs.Router.producer_name(net_atom(network), nn.local_id, in_port),
      in_port: in_port,
      buffer: in_port_def && in_port_def.buffer,
      delay: manifest.delay_ms,
      rate: manifest.rate,
      concurrency: Map.get(network.deploy.concurrency, nn.local_id, 1),
      handle_message_call: handle_message_call,
      batchers_opt: batchers_opt(batch, Map.get(network.deploy.concurrency, nn.local_id, 1)),
      handle_batch_def: handle_batch_def(batch)
    })
  end

  defp render_join_port(%NetworkNode{} = nn, %Network{} = network, port, port_def) do
    render_pipeline(%{
      network: network,
      nn: nn,
      module: port_module_name(network, nn, port),
      pipeline_name: join_pipeline_name(net_atom(network), nn.local_id, port),
      producer_name: Bloccs.Router.producer_name(net_atom(network), nn.local_id, port),
      in_port: port,
      buffer: port_def && port_def.buffer,
      delay: nil,
      rate: nil,
      concurrency: Map.get(network.deploy.concurrency, nn.local_id, 1),
      handle_message_call: "Bloccs.Runtime.join_arrival(msg, config(), #{inspect(port)})",
      batchers_opt: "",
      handle_batch_def: ""
    })
  end

  # The manifest-declared schemas this node checks inbound payloads against.
  defp schemas_expr(network, manifest) do
    network
    |> Bloccs.Manifest.Schemas.merged()
    |> Bloccs.Manifest.Schemas.for_node(manifest)
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end

  # A node with generic ports is bound per use, so its pipeline must carry the
  # ports resolved for THIS network node, not the unbound ones in the module.
  defp manifest_expr(%Node{ports_in: i, ports_out: o}) do
    if Enum.any?(Map.values(i), & &1.requires) do
      "%{@impl_module.__bloccs_manifest__() | ports_in: #{inspect(i, limit: :infinity)}, " <>
        "ports_out: #{inspect(o, limit: :infinity)}}"
    else
      "@impl_module.__bloccs_manifest__()"
    end
  end

  defp render_pipeline(p) do
    manifest = p.nn.manifest

    producer_opts =
      "[name: #{inspect(p.producer_name)}, network: #{inspect(net_atom(p.network))}, node: #{inspect(p.nn.local_id)}, buffer: #{inspect(p.buffer)}" <>
        if(p.delay, do: ", delay: #{inspect(p.delay)}]", else: "]")

    rate_limiting_opt =
      case p.rate do
        nil ->
          ""

        %{allowed: allowed, interval_ms: interval} ->
          ",\n        rate_limiting: [allowed_messages: #{inspect(allowed)}, interval: #{inspect(interval)}]"
      end

    """
    # Auto-generated by Bloccs.Compiler.Node. Do not edit by hand.
    # Source manifest: #{inspect(manifest.path)}

    defmodule #{inspect(p.module)} do
      @moduledoc false

      use Broadway

      @network_id #{inspect(net_atom(p.network))}
      @local_id   #{inspect(p.nn.local_id)}
      @in_port    #{inspect(p.in_port)}
      @impl_module #{inspect(manifest_module(manifest.contract.pure_core || manifest.contract.effect_shell))}

      def start_link(opts \\\\ []) do
        Broadway.start_link(__MODULE__,
          name: #{inspect(p.pipeline_name)},
          producer: [
            module: {Bloccs.Producer, #{producer_opts}},
            concurrency: 1#{rate_limiting_opt}
          ],
          processors: [default: [concurrency: Keyword.get(opts, :concurrency, #{p.concurrency})]]#{p.batchers_opt}
        )
      end

      def child_spec(opts) do
        %{
          id: __MODULE__,
          start: {__MODULE__, :start_link, [opts]},
          type: :supervisor,
          restart: :permanent,
          shutdown: :infinity
        }
      end

      @impl Broadway
      def handle_message(_, %Broadway.Message{} = msg, _) do
        #{p.handle_message_call}
      end
    #{p.handle_batch_def}
      defp config do
        %Bloccs.Runtime.Config{
          manifest: #{manifest_expr(manifest)},
          network_id: @network_id,
          local_id: @local_id,
          in_port: @in_port,
          config: #{inspect(p.nn.config, limit: :infinity, printable_limit: :infinity)},
          schemas: #{schemas_expr(p.network, manifest)}
        }
      end
    end
    """
  end

  # Broadway `batchers:` option, emitted only for aggregate (`[batch]`) nodes.
  # Aligns at the 6-space indent of the other start_link keyword args.
  defp batchers_opt(nil, _), do: ""

  defp batchers_opt(%{size: size, timeout_ms: timeout}, concurrency) do
    ",\n      batchers: [default: [concurrency: #{inspect(concurrency)}, batch_size: #{inspect(size || 100)}, batch_timeout: #{inspect(timeout || 1000)}]]"
  end

  # `handle_batch/4`, emitted only for aggregate nodes. Indented for the 2-space
  # output column the other functions land at after heredoc dedent.
  defp handle_batch_def(nil), do: ""

  defp handle_batch_def(%{}) do
    """

      @impl Broadway
      def handle_batch(_, messages, _, _) do
        Bloccs.Runtime.process_batch(messages, config())
      end
    """
  end

  defp join_pipeline_name(network_id, node_id, port),
    do: :"bloccs_pipeline__#{network_id}__#{node_id}__#{port}"

  defp net_atom(%Network{id: id}), do: String.to_atom(id)

  defp port_list(map) when map_size(map) == 0, do: [{:default, nil}]
  defp port_list(map), do: Enum.to_list(map)

  defp manifest_module(%{module: mod}), do: mod
end
