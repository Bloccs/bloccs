defmodule Bloccs.Trace do
  @moduledoc """
  Records an execution trace of a running network by attaching to bloccs
  telemetry, and derives structural-coverage obligations from it.

  A recording observes two events, scoped to one network:

    * `[:bloccs, :node, :start]` — a message reached a node's in-port
      (`{:port_in, node, in_port}`).
    * `[:bloccs, :emit]` — a node emitted on an out-port
      (`{:port_out, node, out_port}`) and traversed each downstream edge
      (`{:edge, {from_node, from_port}, {to_node, to_port}}`).

  Those obligation shapes match `Bloccs.Coverage`, so a trace's `reached/1` set
  feeds `Bloccs.Coverage.report/2` directly.

  ## Recording

      rec = Bloccs.Trace.record(:events)
      # ... feed messages through the network ...
      events = Bloccs.Trace.stop(rec)
      reached = Bloccs.Trace.reached(events)

  ## Persistence

  `dump/3` writes a `.bloccs-trace` file (JSON: `{network, events}`); `load/1`
  reads one back into the same event list. The format is deliberately legible —
  a trace is part of the IR you can inspect.
  """

  @events [
    [:bloccs, :node, :start],
    [:bloccs, :emit]
  ]

  @type endpoint :: {atom(), atom()}
  @type event ::
          {:port_in, atom(), atom()}
          | {:emit, atom(), atom(), [endpoint()]}

  @type recording :: %{network: atom(), handler: tuple(), table: :ets.tid(), watcher: pid()}

  @doc "Record bounded telemetry until stop or owner exit."
  def record(network) when is_atom(network) do
    owner = self()
    table = :ets.new(__MODULE__, [:ordered_set, :public, write_concurrency: true])
    :ets.insert(table, {:usage, 0, 0})
    handler = {__MODULE__, network, make_ref()}

    cfg = %{
      network: network,
      table: table,
      limit: Application.get_env(:bloccs, :trace_events, 10_000),
      bytes: Application.get_env(:bloccs, :trace_bytes, 2_000_000)
    }

    :ok = :telemetry.attach_many(handler, @events, &__MODULE__.handle_event/4, cfg)

    {:ok, watcher} =
      Task.Supervisor.start_child(Bloccs.TaskSupervisor, fn ->
        ref = Process.monitor(owner)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :telemetry.detach(handler)
          {:stop, ^handler} -> :ok
        end
      end)

    %{network: network, handler: handler, table: table, watcher: watcher}
  end

  @doc "Detach and read the recording in reservation order."
  @spec stop(recording()) :: [event()]
  def stop(%{handler: handler, table: table, watcher: watcher, network: net}) do
    _ = :telemetry.detach(handler)
    send(watcher, {:stop, handler})
    events = for {index, event} <- :ets.tab2list(table), is_integer(index), do: event
    [{_, count, _}] = :ets.lookup(table, :usage)
    :ets.delete(table)

    if count > length(events),
      do:
        :telemetry.execute([:bloccs, :trace, :truncated], %{lost: count - length(events)}, %{
          network: net
        })

    events
  end

  @doc "Derive the set of reached `Bloccs.Coverage` obligations from events."
  @spec reached([event()]) :: [Bloccs.Coverage.obligation()]
  def reached(events) do
    events
    |> Enum.flat_map(fn
      {:port_in, node, port} ->
        [{:port_in, node, port}]

      {:emit, from, port, targets} ->
        [{:port_out, from, port} | Enum.map(targets, &{:edge, {from, port}, &1})]
    end)
    |> Enum.uniq()
  end

  @doc false
  def handle_event([:bloccs, :node, :start], _, %{network: net} = m, %{network: net} = cfg),
    do: append(cfg, {:port_in, m.node, m.in_port})

  def handle_event([:bloccs, :emit], _, %{network: net} = m, %{network: net} = cfg),
    do: append(cfg, {:emit, m.from_node, m.from_port, m.targets})

  def handle_event(_, _, _, _), do: :ok

  defp append(cfg, event) do
    [n, bytes] =
      :ets.update_counter(cfg.table, :usage, [{2, 1}, {3, :erlang.external_size(event)}])

    if n <= cfg.limit and bytes <= cfg.bytes, do: :ets.insert(cfg.table, {n, event})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # ---------------- persistence (.bloccs-trace, JSON) ----------------

  @doc "Write `events` to a `.bloccs-trace` file (JSON) for network `network_id`."
  @spec dump([event()], atom(), Path.t()) :: :ok | {:error, term()}
  def dump(events, network_id, path) do
    with {:ok, json} <- encode(events, network_id) do
      File.write(path, json)
    end
  end

  def encode(events, network_id),
    do:
      Jason.encode(
        %{"network" => to_string(network_id), "events" => Enum.map(events, &encode_event/1)},
        pretty: true
      )

  @doc """
  Load a `.bloccs-trace` file back into an event list.

  Node/port names are decoded with `String.to_existing_atom/1` — a trace is an
  input file, and minting new atoms from one would let a corrupt (or hostile)
  trace grow the atom table without bound. Names that don't correspond to any
  known atom can't match a coverage obligation anyway, so events carrying them
  are dropped. (Load the trace after parsing the network manifest, which is
  what mints the legitimate names — `mix bloccs.coverage` already does.)
  """
  @spec load(Path.t()) :: {:ok, [event()]} | {:error, term()}
  def load(path) do
    with {:ok, text} <- File.read(path),
         {:ok, doc} <- Jason.decode(text) do
      case doc do
        %{"events" => raw} when is_list(raw) ->
          {:ok, raw |> Enum.map(&decode_event/1) |> Enum.reject(&is_nil/1)}

        _ ->
          {:error, :malformed_trace}
      end
    end
  end

  defp encode_event({:port_in, node, port}) do
    %{"kind" => "port_in", "node" => to_string(node), "port" => to_string(port)}
  end

  defp encode_event({:emit, from, port, targets}) do
    %{
      "kind" => "emit",
      "node" => to_string(from),
      "port" => to_string(port),
      "targets" =>
        Enum.map(targets, fn {n, p} -> %{"node" => to_string(n), "port" => to_string(p)} end)
    }
  end

  defp decode_event(%{"kind" => "port_in", "node" => n, "port" => p}) do
    case endpoint(n, p) do
      {node, port} -> {:port_in, node, port}
      nil -> nil
    end
  end

  defp decode_event(%{"kind" => "emit", "node" => n, "port" => p, "targets" => ts})
       when is_list(ts) do
    case endpoint(n, p) do
      {node, port} ->
        targets =
          ts
          |> Enum.map(fn
            %{"node" => tn, "port" => tp} -> endpoint(tn, tp)
            _ -> nil
          end)
          |> Enum.reject(&is_nil/1)

        {:emit, node, port, targets}

      nil ->
        nil
    end
  end

  defp decode_event(_), do: nil

  defp endpoint(n, p) when is_binary(n) and is_binary(p) do
    {String.to_existing_atom(n), String.to_existing_atom(p)}
  rescue
    ArgumentError -> nil
  end

  defp endpoint(_, _), do: nil
end
