defmodule Bloccs.Effects.HTTP do
  @moduledoc """
  HTTP effect facade + backend behaviour.

  A node's effect-shell calls `Bloccs.Effects.HTTP.post/3` / `get/2` against the
  capability struct in `ctx.effects.http`. The facade dispatches to whichever
  backend built that struct — `Bloccs.Effects.HTTP.Mock` in tests,
  `Bloccs.Effects.HTTP.Req` in production — so node source never names a
  concrete backend. Backends `@behaviour Bloccs.Effects.HTTP`.

  Allowlist/method enforcement is the backend's responsibility (every shipped
  backend enforces it before doing I/O); the facade is pure dispatch.
  """

  @typedoc "A `[effects].http` declaration: allowed hosts + methods."
  @type declaration :: %{allow: [String.t()], methods: [String.t()]}
  @typedoc "A backend capability struct (e.g. %HTTP.Mock{} / %HTTP.Req{})."
  @type cap :: struct()
  @type response :: {:ok, map()} | {:error, term()}

  @callback new(declaration()) :: cap()
  @callback post(cap(), String.t(), term()) :: response()
  @callback get(cap(), String.t()) :: response()

  @doc "POST `body` to `url` through the bound HTTP backend."
  @spec post(cap(), String.t(), term()) :: response()
  def post(cap, url, body), do: Bloccs.Effects.dispatch(:http, cap, :post, [url, body])

  @doc "GET `url` through the bound HTTP backend."
  @spec get(cap(), String.t()) :: response()
  def get(cap, url, headers), do: request(cap, :get, url, nil, headers)
  def post(cap, url, body, headers), do: request(cap, :post, url, body, headers)
  def put(cap, url, body, headers \\ []), do: request(cap, :put, url, body, headers)
  def patch(cap, url, body, headers \\ []), do: request(cap, :patch, url, body, headers)
  def delete(cap, url, headers \\ []), do: request(cap, :delete, url, nil, headers)

  defp request(cap, method, url, body, headers) do
    headers =
      Enum.map(headers, fn {k, v} ->
        k = String.downcase(to_string(k))

        if k in ~w(host content-length transfer-encoding connection upgrade accept-encoding) or
             not Regex.match?(~r/\A[a-z0-9_-]+\z/, k) or not is_binary(v) or
             String.contains?(v, ["\r", "\n"]),
           do: Bloccs.Effects.deny!(:http, "invalid request header")

        {k, v}
      end)

    Bloccs.Effects.dispatch(:http, cap, :request_with_headers, [method, url, body, headers])
  end

  def get(cap, url), do: Bloccs.Effects.dispatch(:http, cap, :get, [url])
end

defmodule Bloccs.Effects.DB do
  @moduledoc """
  DB effect facade + backend behaviour.

  Nodes call `Bloccs.Effects.DB.insert/3` / `get/3` / `all/3` / `one/3` against
  `ctx.effects.db`; the facade dispatches to the bound backend (`DB.Mock` in
  tests, `DB.Ecto` against a real repo in production). Scope enforcement
  (`"table:action"`, where action is `insert` or `read`) is the backend's job.
  Backends `@behaviour Bloccs.Effects.DB`.

  ## Reads

  `get/3` looks a row up by primary key (`id`); `all/3` and `one/3` filter by a
  **restricted equality spec** — a map of `column => value`, ANDed (deliberately
  not a query language). All three require a `"table:read"` scope and return rows
  as **string-keyed maps**, regardless of backend. Reads belong in `effect_shell`
  (a read touches the world); feed the result into pure logic by emitting the
  enriched payload to a downstream node, or read-and-reply in one shell for
  request/response.
  """

  @type declaration :: %{allow: [String.t()]}
  @type cap :: struct()
  @type table :: atom() | String.t()
  @type attrs :: keyword() | map()
  @typedoc "An ANDed equality filter: `%{column => value}`. Empty matches all."
  @type filter :: map()
  @type row :: %{optional(String.t()) => term()}
  @typedoc """
  A column assignment for `update/4`: a literal value sets `col = value`; the
  tuple `{:inc, n}` sets `col = col + n` (a negative `n` decrements), which is an
  *atomic* read-free increment — the right primitive for counters.
  """
  @type change :: term() | {:inc, number()}
  @typedoc "A step for the declarative `transaction/2` form."
  @type op ::
          {:insert, table(), attrs()}
          | {:update, table(), id :: term(), %{optional(term()) => change()}}
          | {:delete, table(), id :: term()}

  @callback new(declaration()) :: cap()
  @callback insert(cap(), table(), attrs()) :: {:ok, map()} | {:error, term()}
  @callback get(cap(), table(), id :: term()) :: {:ok, row() | nil} | {:error, term()}
  @callback all(cap(), table(), filter()) :: {:ok, [row()]} | {:error, term()}
  @callback one(cap(), table(), filter()) ::
              {:ok, row() | nil} | {:error, :multiple_results | term()}
  @callback update(cap(), table(), id :: term(), %{optional(term()) => change()}) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback delete(cap(), table(), id :: term()) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback transaction(cap(), (cap() -> {:ok, term()} | {:error, term()}) | [op()]) ::
              {:ok, term()} | {:error, term()}

  @doc "Insert `attrs` into `table` through the bound DB backend."
  @spec insert(cap(), table(), attrs()) :: {:ok, map()} | {:error, term()}
  def insert(cap, table, attrs), do: Bloccs.Effects.dispatch(:db, cap, :insert, [table, attrs])

  @doc "Fetch the row in `table` whose primary key (`id`) is `id`, or `nil`."
  @spec get(cap(), table(), term()) :: {:ok, row() | nil} | {:error, term()}
  def get(cap, table, id), do: Bloccs.Effects.dispatch(:db, cap, :get, [table, id])

  @doc "Fetch every row in `table` matching `filter` (empty filter = all rows)."
  @spec all(cap(), table(), filter()) :: {:ok, [row()]} | {:error, term()}
  def all(cap, table, filter, opts),
    do: Bloccs.Effects.dispatch(:db, cap, :all, [table, filter, opts])

  def all(cap, table, filter \\ %{}), do: Bloccs.Effects.dispatch(:db, cap, :all, [table, filter])

  @doc """
  Fetch the single row in `table` matching `filter`. Returns `{:ok, nil}` for no
  match and `{:error, :multiple_results}` if more than one matches.
  """
  @spec one(cap(), table(), filter()) :: {:ok, row() | nil} | {:error, term()}
  def one(cap, table, filter), do: Bloccs.Effects.dispatch(:db, cap, :one, [table, filter])

  @doc """
  Update the row in `table` with primary key `id`, applying `changes`
  (`%{column => value | {:inc, n}}`). Returns `{:ok, rows_updated}` (0 or 1).
  """
  @spec update(cap(), table(), term(), %{optional(term()) => change()}) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def update(cap, table, id, changes),
    do: Bloccs.Effects.dispatch(:db, cap, :update, [table, id, changes])

  @doc "Delete the row in `table` with primary key `id`. Returns `{:ok, rows_deleted}`."
  @spec delete(cap(), table(), term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def delete(cap, table, id), do: Bloccs.Effects.dispatch(:db, cap, :delete, [table, id])

  @doc """
  Run a unit of work atomically. The second argument is either:

  - a **function** `fn db -> {:ok, result} | {:error, reason} end` — `db` is the
    same capability, so DB calls inside run in the transaction; returning
    `{:error, _}` (or raising) rolls everything back; or
  - a **list of ops** (`t:op/0`) run in order, short-circuiting on the first
    `{:error, _}` (returned as `{:error, {index, reason}}`).

  Returns `{:ok, result}` (the function's result, or the list of per-op results)
  or `{:error, reason}`. Each inner op is scope-checked like a standalone call.
  """
  @spec transaction(cap(), (cap() -> {:ok, term()} | {:error, term()}) | [op()]) ::
          {:ok, term()} | {:error, term()}
  def transaction(cap, fun_or_ops),
    do: Bloccs.Effects.dispatch(:db, cap, :transaction, [fun_or_ops])
end

defmodule Bloccs.Effects.DB.Transaction do
  @moduledoc false
  @doc false
  # Shared by backends: dispatch a transaction's body (function or op-list).
  @spec run_txn(struct(), (struct() -> term()) | [term()]) :: {:ok, term()} | {:error, term()}
  def run_txn(cap, fun) when is_function(fun, 1), do: fun.(cap)
  def run_txn(cap, ops) when is_list(ops), do: run_ops(cap, ops)

  defp run_ops(cap, ops) do
    ops
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {op, i}, {:ok, acc} ->
      case apply_op(cap, op) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        {:error, reason} -> {:halt, {:error, {i, reason}}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp apply_op(cap, {:insert, table, attrs}), do: cap.__struct__.insert(cap, table, attrs)

  defp apply_op(cap, {:update, table, id, changes}),
    do: cap.__struct__.update(cap, table, id, changes)

  defp apply_op(cap, {:delete, table, id}), do: cap.__struct__.delete(cap, table, id)
end

defmodule Bloccs.Effects.Time do
  @moduledoc """
  Time effect facade + backend behaviour. Nodes call `Bloccs.Effects.Time.now/1`
  against `ctx.effects.time`. Default backend is the real wall clock
  (`Time.System`); tests can bind a frozen-clock backend.
  """

  @type cap :: struct()

  @callback new(term()) :: cap()
  @callback now(cap()) :: DateTime.t()

  @doc "Current time through the bound clock backend."
  @spec now(cap()) :: DateTime.t()
  def now(cap), do: Bloccs.Effects.dispatch(:time, cap, :now, [])
end

defmodule Bloccs.Effects.Random do
  @moduledoc """
  Random effect facade + backend behaviour. Nodes call
  `Bloccs.Effects.Random.int/2` against `ctx.effects.random`.
  """

  @type cap :: struct()

  @callback new(term()) :: cap()
  @callback int(cap(), pos_integer()) :: pos_integer()

  @doc "A random integer in `1..n` through the bound RNG backend."
  @spec int(cap(), pos_integer()) :: pos_integer()
  def int(cap, n), do: Bloccs.Effects.dispatch(:random, cap, :int, [n])
end

defmodule Bloccs.Effects.Log do
  @moduledoc "Declared application logging. Only configured, redacted snapshots are logged."
  def write(cap, data), do: Bloccs.Effects.dispatch(:log, cap, :write, [data])

  defmodule Backend do
    @moduledoc false
    require Logger
    defstruct [:level]

    def new(level) when level in ~w(debug info warning error),
      do: %__MODULE__{level: String.to_existing_atom(level)}

    def new(_), do: Bloccs.Effects.deny!(:log, "expected debug, info, warning or error")

    def write(%__MODULE__{level: level}, data) do
      Logger.log(level, Bloccs.Inspect.render(data, Bloccs.Inspect.config()))
    end
  end
end
