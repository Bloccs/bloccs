defmodule Bloccs.Producer.Acknowledger do
  @moduledoc false
  @behaviour Broadway.Acknowledger

  @impl true
  def ack(_ack_ref, _successful, _failed), do: :ok
end

defmodule Bloccs.Producer do
  @moduledoc """
  A GenStage producer used as the input port of a compiled node.

  Broadway names producer processes itself (e.g.
  `MyPipeline.Broadway.Producer_0`), so we additionally register a stable
  canonical name in `Bloccs.Registry` keyed by `{network_id, node_id, in_port}`.
  `push/3` resolves through the registry.

  ## Back-pressure (v0.4)

  `push/3` is **synchronous** and bounded by the port's `buffer`. When the
  buffer is full the caller is *parked* — the call does not return until a
  downstream consumer drains space — so a slow consumer propagates back-pressure
  up the graph instead of dropping messages. An unbounded port (`buffer: nil`)
  never parks. The wait is bounded by `config :bloccs, :push_timeout` (default
  `:infinity`); on timeout `push/3` returns `{:error, :timeout}` rather than
  blocking forever.
  """

  use GenStage

  @registry Bloccs.Registry

  @doc """
  Start a producer. The `:name` option is the canonical Registry key the router
  pushes to; `:buffer` (optional) bounds the queue for back-pressure.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenStage.start_link(__MODULE__, opts)

  @doc """
  Push a payload into the producer, blocking if the buffer is full until space
  frees (see "Back-pressure"). `meta` becomes the `Broadway.Message`'s
  `:metadata` (the runtime uses `:bloccs_attempt` for retries).

  Returns `:ok`, `:no_producer` (name not registered), or `{:error, :timeout}`
  (waited past `:push_timeout`). A full waiting queue returns `{:error, :overloaded}`.
  """
  @spec push(atom(), term(), map(), timeout()) ::
          :ok | :no_producer | {:error, :timeout | :overloaded}
  def push(name, payload, meta \\ %{}, timeout \\ :infinity) do
    timeout = min(timeout, push_timeout())

    deadline =
      if timeout == :infinity, do: timeout, else: System.monotonic_time(:millisecond) + timeout

    case lookup(name) do
      [{pid, _}] ->
        try do
          GenStage.call(pid, {:push, payload, meta, deadline}, timeout)
        catch
          :exit, {:timeout, _} -> {:error, :timeout}
          :exit, _ -> :no_producer
        end

      [] ->
        :no_producer
    end
  end

  @doc """
  Re-enqueue a payload after `delay_ms` (used by the runtime to schedule a retry
  with backoff). The timer lives outside the producer and the canonical name is
  re-resolved when it fires, so a producer restart between scheduling and firing
  doesn't silently swallow the retry — if the name is still gone at fire time,
  a `[:bloccs, :producer, :enqueue_lost]` event is emitted and any idempotency
  reservation carried in `meta[:bloccs_dedup]` is released. If the buffer is
  full when the timer fires, the retry waits in the admission queue.
  Returns `:ok`, `:overloaded` or `:no_producer`.
  """
  @spec push_after(atom(), term(), map(), non_neg_integer()) :: :ok | :no_producer | :overloaded
  def push_after(name, payload, meta, delay_ms) do
    case lookup(name) do
      [{_pid, _}] ->
        case Task.Supervisor.start_child(Bloccs.RetrySupervisor, fn ->
               Process.sleep(delay_ms)
               push_scheduled(name, payload, meta)
             end) do
          {:ok, _} -> :ok
          {:error, _} -> :overloaded
        end

      [] ->
        :no_producer
    end
  end

  @doc false
  # Timer target for push_after/4: deliver the delayed enqueue, re-resolving
  # the producer by name so the message follows a restarted producer process.
  def push_scheduled(name, payload, meta) do
    owner_ok =
      case meta[:bloccs_origin] do
        {network, _, pid} when is_pid(pid) ->
          match?({:ok, %{pid: ^pid}}, Bloccs.Discovery.lookup(network)) and Process.alive?(pid)

        _ ->
          true
      end

    case if(owner_ok, do: lookup(name), else: []) do
      [{pid, _}] ->
        send(pid, {:enqueue, payload, meta})
        :ok

      [] ->
        lost(name, meta)
    end
  end

  defp lost(name, meta) do
    # The producer disappeared between scheduling and firing (teardown or
    # a restart that lost the registration). The work is lost — that's the
    # documented non-durability — but it must never be lost silently, and
    # it must not leave the idempotency key wedged until the TTL sweep.
    case Map.get(meta, :bloccs_dedup) do
      {scope, key} -> Bloccs.Idempotency.release(scope, key)
      _ -> :ok
    end

    with {network, node, _} <- meta[:bloccs_origin],
         %{trace_id: trace} <- Bloccs.Lineage.of(meta) do
      Bloccs.Collector.report_error(network, trace, %Bloccs.EffectError{
        network: network,
        node: node,
        attempt: meta[:bloccs_attempt],
        phase: :dispatch,
        reason: :enqueue_lost
      })
    end

    :telemetry.execute(
      [:bloccs, :producer, :enqueue_lost],
      %{},
      Map.merge(
        %{name: name, attempt: Map.get(meta, :bloccs_attempt)},
        case meta[:bloccs_origin] do
          {net, node, _} -> %{network: net, node: node}
          _ -> %{}
        end
      )
    )

    :no_producer
  end

  @typedoc """
  A point-in-time snapshot of a producer's queue, for observability.

  `buffer` is the configured maximum (`:unbounded` when the port has no
  `buffer`); `utilization` is `size / buffer` (0.0 when unbounded).
  """
  @type stats :: %{
          size: non_neg_integer(),
          buffer: pos_integer() | :unbounded,
          blocked: non_neg_integer(),
          pending_demand: non_neg_integer(),
          utilization: float()
        }

  @doc """
  Snapshot a producer's queue state by canonical `name`. A bounded, safe call
  (5s timeout) — never reach into the process with `:sys`. Returns `:no_producer`
  if the name isn't registered, `{:error, :timeout}` if the producer is wedged.
  """
  @spec stats(atom()) :: {:ok, stats()} | :no_producer | {:error, :timeout}
  def stats(name) do
    case lookup(name) do
      [{pid, _}] ->
        try do
          {:ok, GenStage.call(pid, :bloccs_stats, 5_000)}
        catch
          :exit, {:timeout, _} -> {:error, :timeout}
          :exit, _ -> :no_producer
        end

      [] ->
        :no_producer
    end
  end

  @impl GenStage
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    {:ok, _} = Registry.register(@registry, name, nil)

    {:producer,
     %{
       queue: :queue.new(),
       pending_demand: 0,
       name: name,
       network: opts[:network],
       node: opts[:node],
       # nil = unbounded (the [ports.in].<port>.buffer manifest field)
       buffer: Keyword.get(opts, :buffer),
       # nil = no delay; otherwise hold each push this many ms (the [delay] field)
       delay: Keyword.get(opts, :delay),
       delayed: 0,
       size: 0,
       # callers parked waiting for buffer space: {from, payload, meta}
       blocked: :queue.new()
     }}
  end

  @impl GenStage
  def handle_demand(incoming_demand, state) do
    {events, state} = drain(%{state | pending_demand: state.pending_demand + incoming_demand}, [])
    {:noreply, events, state}
  end

  @impl GenStage
  def handle_call({:push, payload, meta, deadline}, from, state) do
    cond do
      expired?(deadline) ->
        {:reply, {:error, :timeout}, [], state}

      room?(state) ->
        {events, state} = admit(state, payload, meta) |> drain([])
        {:reply, :ok, events, state}

      :queue.len(state.blocked) >= Application.get_env(:bloccs, :max_pending, 10_000) ->
        {:reply, {:error, :overloaded}, [], state}

      true ->
        :telemetry.execute(
          [:bloccs, :producer, :backpressure],
          %{size: state.size + state.delayed},
          %{name: state.name, network: state.network, node: state.node, buffer: state.buffer}
        )

        ref = Process.monitor(elem(from, 0))

        timer =
          if deadline != :infinity,
            do:
              Process.send_after(
                self(),
                {:cancel, ref},
                max(0, deadline - System.monotonic_time(:millisecond))
              )

        {:noreply, [],
         %{
           state
           | blocked: :queue.in({{from, deadline, ref, timer}, payload, meta}, state.blocked)
         }}
    end
  end

  @impl GenStage
  def handle_call(:bloccs_stats, _from, state) do
    buffer = state.buffer

    stats = %{
      size: state.size + state.delayed,
      buffer: buffer || :unbounded,
      blocked: :queue.len(state.blocked),
      pending_demand: state.pending_demand,
      utilization: if(buffer, do: (state.size + state.delayed) / buffer, else: 0.0)
    }

    {:reply, stats, [], state}
  end

  @impl GenStage
  def handle_info({:DOWN, ref, :process, _, _}, state), do: handle_info({:cancel, ref}, state)

  def handle_info({:cancel, ref}, state) do
    Process.demonitor(ref, [:flush])

    blocked =
      :queue.filter(
        fn
          {{from, _, ^ref, timer}, _, _} ->
            _ = if timer, do: Process.cancel_timer(timer)
            GenStage.reply(from, {:error, :timeout})
            false

          _ ->
            true
        end,
        state.blocked
      )

    {:noreply, [], %{state | blocked: blocked}}
  end

  def handle_info({:ready, payload, meta}, state) do
    {events, state} = enqueue(%{state | delayed: state.delayed - 1}, payload, meta) |> drain([])
    {:noreply, events, state}
  end

  def handle_info({:enqueue, payload, meta}, state) do
    if :queue.len(state.blocked) >= Application.get_env(:bloccs, :max_pending, 10_000) do
      _ = lost(state.name, meta)
      {:noreply, [], state}
    else
      state = %{state | blocked: :queue.in({:retry, payload, meta}, state.blocked)}
      {events, state} = drain(state, [])
      {:noreply, events, state}
    end
  end

  defp expired?(:infinity), do: false
  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline
  defp room?(%{buffer: nil, delay: nil}), do: true
  defp room?(state), do: state.size + state.delayed < (state.buffer || 10_000)

  defp admit(%{delay: delay} = state, payload, meta) when is_integer(delay) and delay > 0 do
    Process.send_after(self(), {:ready, payload, meta}, delay)
    %{state | delayed: state.delayed + 1}
  end

  defp admit(state, payload, meta), do: enqueue(state, payload, meta)

  defp enqueue(state, payload, meta),
    do: %{state | queue: :queue.in({payload, meta}, state.queue), size: state.size + 1}

  # Deliver queued events to pending demand, then admit parked callers into the
  # freed space, repeating until neither makes progress.
  defp drain(state, acc) do
    {events, state} = deliver(state)
    {admitted, state} = admit_blocked(state)

    if events == [] and admitted == 0 do
      {Enum.reverse(acc), state}
    else
      drain(state, Enum.reverse(events, acc))
    end
  end

  defp deliver(%{pending_demand: 0} = state), do: {[], state}

  defp deliver(state) do
    {messages, q, demand} = take(state.queue, state.pending_demand, [])
    {messages, %{state | queue: q, pending_demand: demand, size: state.size - length(messages)}}
  end

  # Admit parked callers while there is buffer room, replying :ok to each.
  defp admit_blocked(state, count \\ 0) do
    if room?(state) do
      case :queue.out(state.blocked) do
        {:empty, _} ->
          {count, state}

        {{:value, {:retry, payload, meta}}, rest} ->
          admit_blocked(enqueue(%{state | blocked: rest}, payload, meta), count + 1)

        {{:value, {{from, deadline, ref, timer}, payload, meta}}, rest} ->
          Process.demonitor(ref, [:flush])
          _ = if timer, do: Process.cancel_timer(timer)
          state = %{state | blocked: rest}

          if expired?(deadline) or not Process.alive?(elem(from, 0)) do
            GenStage.reply(from, {:error, :timeout})
            admit_blocked(state, count)
          else
            GenStage.reply(from, :ok)
            admit_blocked(admit(state, payload, meta), count + 1)
          end
      end
    else
      {count, state}
    end
  end

  defp take(queue, 0, acc), do: {Enum.reverse(acc), queue, 0}

  defp take(queue, demand, acc) do
    case :queue.out(queue) do
      {:empty, _} ->
        {Enum.reverse(acc), queue, demand}

      {{:value, {payload, meta}}, rest} ->
        # Every message that enters a producer gets a lineage: internal hops
        # already carry one (stamped by Router.dispatch); a bare external push
        # (meta without lineage) becomes a tracked root here.
        msg = %Broadway.Message{
          data: payload,
          metadata: Bloccs.Lineage.ensure(meta),
          acknowledger: {Bloccs.Producer.Acknowledger, :ignored, :ignored}
        }

        take(rest, demand - 1, [msg | acc])
    end
  end

  # Shutdown can remove the registry between an admission attempt and lookup.
  defp lookup(name) do
    Registry.lookup(@registry, name)
  rescue
    ArgumentError -> []
  end

  defp push_timeout, do: Application.get_env(:bloccs, :push_timeout, :infinity)
end
