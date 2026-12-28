defmodule Bloccs.Validator do
  @moduledoc """
  Contract validator for parsed node + network manifests.

  Accumulates every problem it finds rather than short-circuiting. Returns
  `:ok` or `{:error, [%Bloccs.Validator.Issue{}]}`.

  Checks for a node:

  - effects use only known capabilities (http, db, time, random, log)
  - port schemas resolve in `Bloccs.Schema` or the network manifest
  - `pure_core` / `effect_shell` MFAs are well-formed
  - retry/timeout/idempotency keys are well-typed

  Checks for a network:

  - every edge `from`/`to` references a known node port
  - edge schemas match across the wire
  - the graph is a DAG (no cycles; v0.1 = DAG-only)
  - `[expose]` references real node ports
  - supervision strategy ∈ valid set
  """

  alias Bloccs.Manifest.{
    Node,
    Network,
    Edge,
    NetworkNode,
    Effects,
    Contract,
    Batch,
    Join,
    Rate,
    Port
  }

  @known_effects [:http, :db, :time, :random, :log]

  defmodule Issue do
    @moduledoc "A structured validation diagnostic."

    @type level :: :error | :warning

    @type t :: %__MODULE__{
            level: level(),
            file: Path.t() | nil,
            scope: String.t(),
            message: String.t()
          }

    defstruct level: :error, file: nil, scope: nil, message: nil
  end

  @doc """
  Validate a parsed node manifest. By default the function existence is NOT
  checked (that's the macro's job at compile time). Network validation resolves schemas by default.
  The node macro defers that check until the network is available.
  """
  @spec validate_node(Node.t(), keyword()) :: :ok | {:error, [Issue.t()]}
  def validate_node(%Node{} = node, opts \\ []) do
    issues =
      List.flatten([
        check_effects(node),
        check_contract(node),
        check_ports(node, opts),
        check_batch(node),
        check_join(node),
        check_rate(node),
        check_delay(node)
      ])

    ok_or_errors(issues)
  end

  @doc """
  Validate a parsed network manifest. Validates each contained node first;
  if any node fails, network-level checks still run so the user sees the
  whole picture.
  """
  @spec validate_network(Network.t(), keyword()) :: :ok | {:error, [Issue.t()]}
  def validate_network(%Network{} = network, opts \\ []) do
    declared = Bloccs.Manifest.Schemas.merged(network)
    opts = Keyword.put(opts, :declared_schemas, declared)

    node_issues =
      Enum.flat_map(network.nodes, fn {local_id, %NetworkNode{manifest: manifest}} ->
        case validate_node(manifest, opts) do
          :ok -> []
          {:error, issues} -> Enum.map(issues, &prepend_scope(&1, "nodes.#{local_id}"))
        end
      end)

    issues =
      List.flatten([
        node_issues,
        check_schemas(network, declared),
        check_edges(network),
        check_acyclic(network),
        check_expose(network),
        check_supervision(network),
        generation_issues(network)
      ])

    ok_or_errors(issues)
  end

  defp ok_or_errors([]), do: :ok
  defp ok_or_errors(issues), do: {:error, Enum.reverse(issues)}

  defp prepend_scope(%Issue{scope: nil} = i, prefix), do: %{i | scope: prefix}
  defp prepend_scope(%Issue{scope: s} = i, prefix), do: %{i | scope: "#{prefix} → #{s}"}

  # ---------- warnings (parsed-but-not-wired manifest fields) ----------

  @doc """
  Return advisory warnings about manifest fields that are accepted by the
  parser but not yet honoured at runtime.

  Returns a flat list of `%Issue{level: :warning}`. Callers decide how to
  surface them — `Bloccs.Node` `__using__/1` emits `IO.warn`; the CLI tasks
  print a yellow block.

  As of v0.4 + subgraph composition, every parsed manifest field is consumed:
  the node-level runtime fields (`[contract].retry` / `timeout_ms` /
  `idempotency`, `[ports.in].<port>.buffer`, `[observability]`) are wired, and
  `[expose]` now drives subgraph composition and the CLI intake. So this
  currently returns `[]`. It is kept as the seam for any future
  parsed-but-unwired field; callers surface whatever it returns.
  """
  @spec warnings(Node.t() | Network.t()) :: [Issue.t()]
  def warnings(%Node{} = node), do: node_warnings(node)

  def warnings(%Network{} = network) do
    Enum.flat_map(network.nodes, fn {local_id, %NetworkNode{manifest: m}} ->
      Enum.map(node_warnings(m), &prepend_scope(&1, "nodes.#{local_id}"))
    end)
  end

  # All parsed manifest fields are consumed; nothing to warn about today.
  defp node_warnings(%Node{}), do: []

  # ---------- node checks ----------

  defp check_effects(%Node{effects: %Effects{} = e, path: path}) do
    declared = Effects.declared(e)
    unknown = declared -- @known_effects

    Enum.map(unknown, fn axis ->
      %Issue{
        file: path,
        scope: "[effects]",
        message:
          "unknown effect capability #{inspect(axis)} " <>
            "(known: #{inspect(@known_effects)})"
      }
    end)
  end

  defp check_contract(%Node{contract: %Contract{} = c, path: path}) do
    [
      check_mfa_shape(c.pure_core, "pure_core", path),
      check_mfa_shape(c.effect_shell, "effect_shell", path),
      check_retry(c.retry, path),
      check_timeout(c.timeout_ms, path),
      check_idempotency(c.idempotency, path)
    ]
  end

  defp check_mfa_shape(nil, _, _), do: []

  defp check_mfa_shape(%{module: m, function: f, arity: a}, _label, _path)
       when is_atom(m) and is_atom(f) and a == 2,
       do: []

  defp check_mfa_shape(other, label, path),
    do: [
      %Issue{
        file: path,
        scope: "[contract].#{label}",
        message: "expected Module.fun/N, got #{inspect(other)}"
      }
    ]

  defp check_retry(nil, _path), do: []

  defp check_retry(%{strategy: s, max: m, on: on} = retry, path)
       when s in ["constant", "linear", "exponential"] and is_integer(m) and m >= 0 and
              is_list(on) do
    base = retry[:base_ms]

    if Enum.all?(on, &is_binary/1) and (is_nil(base) or (is_integer(base) and base >= 0)),
      do: [],
      else: [%Issue{file: path, scope: "[contract].retry", message: "invalid on or base_ms"}]
  end

  defp check_retry(other, path),
    do: [
      %Issue{
        file: path,
        scope: "[contract].retry",
        message: "expected %{strategy, max, on}, got #{inspect(other)}"
      }
    ]

  defp check_timeout(nil, _), do: []
  defp check_timeout(n, _) when is_integer(n) and n > 0, do: []

  defp check_timeout(n, path),
    do: [
      %Issue{
        file: path,
        scope: "[contract].timeout_ms",
        message: "expected positive integer, got #{inspect(n)}"
      }
    ]

  defp check_idempotency(nil, _), do: []
  defp check_idempotency(%{key: k}, _) when is_binary(k), do: []

  defp check_idempotency(other, path),
    do: [
      %Issue{
        file: path,
        scope: "[contract].idempotency",
        message: "expected %{key: \"...\"}, got #{inspect(other)}"
      }
    ]

  defp check_batch(%Node{batch: nil}), do: []

  defp check_batch(%Node{batch: %Batch{size: size, timeout_ms: timeout}, contract: c, path: path}) do
    pos_int = fn
      nil, _ ->
        []

      n, _ when is_integer(n) and n > 0 ->
        []

      n, field ->
        [
          %Issue{
            file: path,
            scope: "[batch].#{field}",
            message: "expected positive integer, got #{inspect(n)}"
          }
        ]
    end

    presence =
      if is_nil(size) and is_nil(timeout) do
        [
          %Issue{
            file: path,
            scope: "[batch]",
            message: "must set at least one of `size` or `timeout_ms`"
          }
        ]
      else
        []
      end

    # The batch path does not yet honour per-message retry / idempotency /
    # timeout, so reject the combination rather than silently ignore it.
    combo =
      [{c.retry, "retry"}, {c.idempotency, "idempotency"}, {c.timeout_ms, "timeout_ms"}]
      |> Enum.filter(fn {v, _} -> not is_nil(v) end)
      |> Enum.map(fn {_, name} ->
        %Issue{
          file: path,
          scope: "[batch]",
          message:
            "a [batch] node cannot also declare [contract].#{name} (unsupported in this version)"
        }
      end)

    pos_int.(size, "size") ++ pos_int.(timeout, "timeout_ms") ++ presence ++ combo
  end

  defp check_join(%Node{join: nil}), do: []

  defp check_join(%Node{
         join: %Join{on: on, timeout_ms: timeout, deadletter: dl},
         ports_in: pin,
         ports_out: pout,
         contract: c,
         batch: batch,
         path: path
       }) do
    arity =
      if map_size(pin) < 2 do
        [
          %Issue{
            file: path,
            scope: "[ports.in]",
            message: "a [join] node needs at least two input ports"
          }
        ]
      else
        []
      end

    on_issue =
      if is_binary(on) and on != "" do
        []
      else
        [
          %Issue{
            file: path,
            scope: "[join].on",
            message: "must be a non-empty correlation field name"
          }
        ]
      end

    timeout_issue =
      cond do
        is_nil(timeout) ->
          []

        is_integer(timeout) and timeout > 0 ->
          []

        true ->
          [
            %Issue{
              file: path,
              scope: "[join].timeout_ms",
              message: "expected positive integer, got #{inspect(timeout)}"
            }
          ]
      end

    dl_issue =
      if is_nil(dl) or Map.has_key?(pout, dl) do
        []
      else
        [
          %Issue{
            file: path,
            scope: "[join].deadletter",
            message: "references unknown out-port #{inspect(dl)}"
          }
        ]
      end

    batch_issue =
      if batch,
        do: [
          %Issue{
            file: path,
            scope: "[join]",
            message: "a node cannot be both a [join] and a [batch]"
          }
        ],
        else: []

    # Like [batch], the join path does not run per-message retry / idempotency /
    # timeout — reject the combination rather than silently ignore it.
    combo =
      [{c.retry, "retry"}, {c.idempotency, "idempotency"}, {c.timeout_ms, "timeout_ms"}]
      |> Enum.filter(fn {v, _} -> not is_nil(v) end)
      |> Enum.map(fn {_, name} ->
        %Issue{
          file: path,
          scope: "[join]",
          message:
            "a [join] node cannot also declare [contract].#{name} (unsupported in this version)"
        }
      end)

    arity ++ on_issue ++ timeout_issue ++ dl_issue ++ batch_issue ++ combo
  end

  defp check_rate(%Node{rate: nil}), do: []

  defp check_rate(%Node{
         rate: %Rate{allowed: allowed, interval_ms: interval},
         join: join,
         path: path
       }) do
    pos = fn
      n, _ when is_integer(n) and n > 0 ->
        []

      n, field ->
        [
          %Issue{
            file: path,
            scope: "[rate].#{field}",
            message: "expected positive integer, got #{inspect(n)}"
          }
        ]
    end

    join_issue =
      if join,
        do: [%Issue{file: path, scope: "[rate]", message: "is not supported on a [join] node"}],
        else: []

    pos.(allowed, "allowed") ++ pos.(interval, "interval_ms") ++ join_issue
  end

  defp check_delay(%Node{delay_ms: nil}), do: []

  defp check_delay(%Node{delay_ms: ms, join: join, path: path}) do
    ms_issue =
      if is_integer(ms) and ms > 0,
        do: [],
        else: [
          %Issue{
            file: path,
            scope: "[delay].ms",
            message: "expected positive integer, got #{inspect(ms)}"
          }
        ]

    join_issue =
      if join,
        do: [%Issue{file: path, scope: "[delay]", message: "is not supported on a [join] node"}],
        else: []

    ms_issue ++ join_issue
  end

  defp check_ports(%Node{ports_in: i, ports_out: o, path: path} = node, opts) do
    require_schemas? = Keyword.get(opts, :require_schemas, true)
    # A schema a manifest declares counts as known. For a node checked alone
    # that is its own `[schemas]`; inside a network it is the network's set.
    declared = Keyword.get(opts, :declared_schemas, node.schemas)

    in_issues =
      Enum.flat_map(i, fn {_, %Port{} = p} ->
        check_one_port(p, "[ports.in]", path, require_schemas?, declared)
      end)

    out_issues =
      Enum.flat_map(o, fn {_, %Port{} = p} ->
        check_one_port(p, "[ports.out]", path, require_schemas?, declared)
      end)

    buffers =
      for {name, p} <- i,
          p.buffer != nil and not (is_integer(p.buffer) and p.buffer > 0),
          do: %Issue{
            file: path,
            scope: "[ports.in].#{name}",
            message: "expected a positive buffer"
          }

    buffers ++ in_issues ++ out_issues ++ check_single_input(node)
  end

  # A node compiles one producer per in-port. A plain node is limited to a single
  # input port (the compiler builds one pipeline for it); a `[join]` node is the
  # exception — it declares several in-ports, each compiled to its own pipeline
  # feeding the correlation buffer. Reject other multi-input manifests with a
  # clear message rather than crashing the compiler downstream.
  defp check_single_input(%Node{join: %Join{}}), do: []

  defp check_single_input(%Node{ports_in: ports_in, path: path}) when map_size(ports_in) > 1 do
    names = ports_in |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &inspect/1)

    [
      %Issue{
        file: path,
        scope: "[ports.in]",
        message:
          "a node may declare at most one input port unless it is a [join] " <>
            "(found #{map_size(ports_in)}: #{names})"
      }
    ]
  end

  defp check_single_input(%Node{}), do: []

  defp check_one_port(%Port{schema: schema, name: name} = port, section, path, require?, declared) do
    cond do
      not is_binary(schema) ->
        [%Issue{file: path, scope: "#{section}.#{name}", message: "schema must be a string"}]

      # A type variable (`$T`). An in-port must bound it with `requires`; an
      # out-port just repeats it. It is bound per use, when the node is wired.
      Regex.match?(~r/^\$[A-Z][A-Za-z0-9_]*$/, schema) ->
        if section == "[ports.in]" and not is_binary(port.requires) do
          [
            %Issue{
              file: path,
              scope: "#{section}.#{name}",
              message: "generic port #{schema} needs `requires = \"Name@N\"`"
            }
          ]
        else
          []
        end

      not Bloccs.Schema.valid_id?(schema) ->
        [
          %Issue{
            file: path,
            scope: "#{section}.#{name}",
            message: "schema #{inspect(schema)} must match Name@N"
          }
        ]

      require? and not Map.has_key?(declared, schema) and Bloccs.Schema.lookup(schema) == :error ->
        [
          %Issue{
            file: path,
            scope: "#{section}.#{name}",
            message: "schema #{schema} is not registered"
          }
        ]

      true ->
        []
    end
  end

  @doc false
  def generation_issues(network) do
    valid = fn name -> Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, to_string(name)) end
    sup = network.supervision
    conc = Map.get(network.deploy, :concurrency, %{})

    ids_ok =
      is_binary(network.id) and valid.(network.id) and
        Enum.all?(network.nodes, fn {key, nn} ->
          key == nn.local_id and Enum.all?(String.split(to_string(key), "."), valid) and
            Enum.all?(Map.keys(nn.manifest.ports_in), valid)
        end)

    links = for e <- network.edges, dest <- e.to, do: {e.from, dest}

    reason =
      cond do
        not ids_ok ->
          "invalid network, node or input identifier"

        not (is_integer(sup.max_restarts) and sup.max_restarts >= 0 and
               is_integer(sup.max_seconds) and sup.max_seconds > 0) ->
          "invalid restart limits"

        Enum.any?(conc, fn {k, v} ->
          not Map.has_key?(network.nodes, k) or not is_integer(v) or v <= 0
        end) ->
          "unknown node or invalid concurrency"

        Enum.uniq(links) != links ->
          "duplicate edge"

        true ->
          modules = [
            Bloccs.Compiler.Network.supervisor_module(network)
            | Enum.flat_map(network.nodes, fn {_, nn} ->
                Bloccs.Compiler.Node.pipeline_modules(network, nn)
              end)
          ]

          files =
            Enum.flat_map(network.nodes, fn {_, nn} -> Bloccs.Compiler.Node.filenames(nn) end)

          cond do
            Enum.uniq(modules) != modules -> "generated module collision"
            Enum.uniq(files) != files -> "generated file collision"
            true -> nil
          end
      end

    if reason, do: [%Issue{file: network.path, scope: "[network]", message: reason}], else: []
  end

  # ---------- network checks ----------

  # Manifest-declared schemas: every declaration of a name must have the same
  # fields, and a schema named as a field type must be declared too.
  defp check_schemas(%Network{path: path} = network, declared) do
    conflicts =
      for {id, files} <- Bloccs.Manifest.Schemas.conflicts(network) do
        %Issue{
          file: path,
          scope: "[schemas].#{id}",
          message:
            "is declared with different fields in " <>
              Enum.map_join(files, ", ", &Path.relative_to_cwd(&1 || "(no path)"))
        }
      end

    dangling =
      for {id, field, ref} <- Bloccs.Manifest.Schemas.dangling_refs(declared) do
        %Issue{
          file: path,
          scope: "[schemas].#{id}",
          message: "field #{field} names #{ref}, which no manifest declares"
        }
      end

    cycles =
      for id <- Map.keys(declared),
          Bloccs.Schema.cyclic?(id, declared),
          do: %Issue{file: path, scope: "[schemas].#{id}", message: "unsatisfiable schema cycle"}

    unresolved =
      for {node, nn} <- network.nodes,
          {port, %{schema: "$" <> _}} <- nn.manifest.ports_out,
          do: %Issue{file: path, scope: "[nodes].#{node}.#{port}", message: "unbound output type"}

    conflicts ++ dangling ++ cycles ++ unresolved
  end

  defp check_edges(%Network{nodes: nodes, edges: edges, path: path}) do
    Enum.flat_map(edges, fn %Edge{from: from, to: tos} = edge ->
      check_from = check_endpoint(:out, from, nodes, path, edge)
      check_tos = Enum.flat_map(tos, &check_endpoint(:in, &1, nodes, path, edge))
      schema_match = check_edge_schemas(edge, nodes, path)
      check_from ++ check_tos ++ schema_match
    end)
  end

  defp check_endpoint(direction, {local_id, port}, nodes, path, edge) do
    case Map.fetch(nodes, local_id) do
      :error ->
        [
          %Issue{
            file: path,
            scope: "[[edges]]",
            message: "edge #{format_edge(edge)} references unknown node #{inspect(local_id)}"
          }
        ]

      {:ok, %NetworkNode{manifest: m}} ->
        ports =
          case direction do
            :out -> m.ports_out
            :in -> m.ports_in
          end

        if Map.has_key?(ports, port) do
          []
        else
          [
            %Issue{
              file: path,
              scope: "[[edges]]",
              message:
                "edge #{format_edge(edge)} references unknown port " <>
                  "#{inspect(local_id)}.#{port} (#{direction})"
            }
          ]
        end
    end
  end

  defp check_edge_schemas(%Edge{from: {fn_id, fp}, to: tos} = edge, nodes, path) do
    with {:ok, %NetworkNode{manifest: from_m}} <- Map.fetch(nodes, fn_id),
         {:ok, %Port{schema: from_schema}} <- Map.fetch(from_m.ports_out, fp) do
      Enum.flat_map(tos, fn {tn_id, tp} ->
        with {:ok, %NetworkNode{manifest: to_m}} <- Map.fetch(nodes, tn_id),
             {:ok, %Port{schema: to_schema}} <- Map.fetch(to_m.ports_in, tp) do
          if from_schema == to_schema do
            []
          else
            [
              %Issue{
                file: path,
                scope: "[[edges]]",
                message:
                  "edge #{format_edge(edge)} schema mismatch: " <>
                    "#{fn_id}.#{fp}=#{from_schema} but #{tn_id}.#{tp}=#{to_schema}"
              }
            ]
          end
        else
          _ -> []
        end
      end)
    else
      _ -> []
    end
  end

  defp format_edge(%Edge{from: {fn_id, fp}, to: tos}) do
    "#{fn_id}.#{fp} → " <>
      Enum.map_join(tos, ", ", fn {tn, tp} -> "#{tn}.#{tp}" end)
  end

  defp check_acyclic(%Network{nodes: nodes, edges: edges, path: path}) do
    adjacency =
      Enum.reduce(edges, %{}, fn %Edge{from: {f, _}, to: tos}, acc ->
        targets = Enum.map(tos, fn {t, _} -> t end)
        Map.update(acc, f, targets, &(&1 ++ targets))
      end)

    case detect_cycle(Map.keys(nodes), adjacency) do
      {:cycle, path_nodes} ->
        [
          %Issue{
            file: path,
            scope: "[[edges]]",
            message:
              "network contains a cycle: " <>
                Enum.join(path_nodes, " → ")
          }
        ]

      :ok ->
        []
    end
  end

  defp detect_cycle(nodes, adjacency) do
    nodes
    |> Enum.reduce_while(MapSet.new(), fn n, done ->
      case dfs(n, adjacency, done, []) do
        {:ok, done} -> {:cont, done}
        {:cycle, p} -> {:halt, {:cycle, p}}
      end
    end)
    |> case do
      {:cycle, p} -> {:cycle, p}
      %MapSet{} -> :ok
    end
  end

  # Colored DFS: `path` is the grey stack (revisiting it = cycle), `done` is
  # the black set, threaded through every call and across roots so each node
  # is expanded at most once. Without it, diamond-shaped DAGs explode to
  # O(2^depth) path enumerations.
  defp dfs(node, adjacency, done, path) do
    cond do
      node in path ->
        cycle = path |> Enum.reverse() |> Enum.drop_while(&(&1 != node))
        {:cycle, cycle ++ [node]}

      MapSet.member?(done, node) ->
        {:ok, done}

      true ->
        children = Map.get(adjacency, node, [])
        new_path = [node | path]

        children
        |> Enum.reduce_while({:ok, done}, fn child, {:ok, acc_done} ->
          case dfs(child, adjacency, acc_done, new_path) do
            {:ok, d} -> {:cont, {:ok, d}}
            err -> {:halt, err}
          end
        end)
        |> case do
          {:ok, d} -> {:ok, MapSet.put(d, node)}
          err -> err
        end
    end
  end

  defp check_expose(%Network{expose: e, nodes: nodes, path: path}) do
    in_issues =
      Enum.flat_map(e.in, fn {expose_name, {nid, port}} ->
        if endpoint_exists?(nodes, nid, port, :in) do
          []
        else
          [
            %Issue{
              file: path,
              scope: "[expose].in.#{expose_name}",
              message: "references unknown port #{nid}.#{port}"
            }
          ]
        end
      end)

    out_issues =
      Enum.flat_map(e.out, fn {expose_name, {nid, port}} ->
        if endpoint_exists?(nodes, nid, port, :out) do
          []
        else
          [
            %Issue{
              file: path,
              scope: "[expose].out.#{expose_name}",
              message: "references unknown port #{nid}.#{port}"
            }
          ]
        end
      end)

    in_issues ++ out_issues
  end

  defp endpoint_exists?(nodes, local_id, port, direction) do
    case Map.fetch(nodes, local_id) do
      {:ok, %NetworkNode{manifest: m}} ->
        ports =
          case direction do
            :in -> m.ports_in
            :out -> m.ports_out
          end

        Map.has_key?(ports, port)

      _ ->
        false
    end
  end

  defp check_supervision(%Network{supervision: s, path: path}) do
    if s.strategy in Bloccs.Manifest.Supervision.valid_strategies() do
      []
    else
      [
        %Issue{
          file: path,
          scope: "[supervision].strategy",
          message: "unknown strategy #{inspect(s.strategy)}"
        }
      ]
    end
  end
end
