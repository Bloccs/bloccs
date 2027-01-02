defmodule Bloccs.Effects.DB.Ecto do
  @moduledoc """
  Real DB backend that writes through an Ecto repo — with **no compile-time
  dependency on Ecto**. It performs a schemaless `repo.insert_all(table, [row])`
  via a runtime call on the repo module you configure, so the published `bloccs`
  package never forces `ecto`/`postgrex` on consumers who don't use the DB axis.

  ## Setup

  Add `ecto_sql` + your driver (e.g. `postgrex`) to *your* app, define a repo,
  then point bloccs at it:

      config :bloccs, :effect_backends, db: Bloccs.Effects.DB.Ecto
      config :bloccs, Bloccs.Effects.DB.Ecto, repo: MyApp.Repo

  Nodes keep calling `Bloccs.Effects.DB.insert(ctx.effects.db, table, attrs)` —
  no node changes when you switch from the mock.

  ## Semantics

  - The declared `"table:insert"` / `"table:read"` scope is enforced; a violation
    raises `Bloccs.Effects.Denied` (like the mock).
  - On success `insert/3` returns `{:ok, row}`. If you configure `returning`
    columns (below), database-generated values (e.g. an auto-increment `id`) are
    merged into the returned row; otherwise the row is just the attrs you inserted.
  - A repo/database error is caught and returned as `{:error, exception}`.

  ## Reads

  `get/3` / `all/3` / `one/3` run a parameterized `repo.query!/2` (the only path
  that needs no compile-time `Ecto.Query` macro) and return rows as **string-keyed
  maps**. The filter is ANDed equality only (`%{column => value}`). Placeholders
  are chosen from `repo.__adapter__/0` — `$1, $2, …` for
  `Ecto.Adapters.Postgres`, `?` otherwise (SQLite3 / MyXQL). Identifiers are
  double-quoted, so **Postgres and SQLite3 are supported**; back-tick dialects
  (MySQL) are not in this version — implement the `Bloccs.Effects.DB` behaviour
  directly for those.

  > Table and column names are interpolated into SQL (values are always
  > parameterized), so every identifier is validated against
  > `[A-Za-z_][A-Za-z0-9_]*` before any SQL is built — a name that doesn't
  > match (e.g. one derived from a message payload) raises
  > `Bloccs.Effects.Denied` instead of reaching the database.

  ## Returning generated columns

  A schemaless `insert_all` needs an explicit column list to echo generated
  values. Configure one list, applied to every insert (set it to your primary
  key — tables lacking those columns will error):

      config :bloccs, Bloccs.Effects.DB.Ecto, repo: MyApp.Repo, returning: [:id]

  For a fully custom datastore, implement the `Bloccs.Effects.DB` behaviour
  directly instead of using this adapter.
  """

  @behaviour Bloccs.Effects.DB

  alias Bloccs.Effects

  defstruct allow: [], repo: nil, returning: nil

  @type t :: %__MODULE__{
          allow: [String.t()],
          repo: module() | nil,
          returning: [atom()] | nil
        }

  @impl true
  def new(%{allow: allow}) do
    cfg = Application.get_env(:bloccs, __MODULE__, [])

    if cfg[:repo] && not Code.ensure_loaded?(cfg[:repo]),
      do: raise(ArgumentError, "repo unavailable")

    %__MODULE__{allow: allow, repo: cfg[:repo], returning: cfg[:returning]}
  end

  # Identifiers (table and column names) are interpolated into SQL — values
  # are always parameterized, but an identifier derived from a message payload
  # would be an injection vector. Anything that isn't a bare SQL identifier is
  # denied before any SQL is built. Must run OUTSIDE the do_* helpers: their
  # rescue clauses would swallow the Denied into an {:error, _} tuple.
  @identifier ~r/^[A-Za-z_][A-Za-z0-9_]*\z/

  defp check_identifiers!(names) do
    Enum.each(names, fn name ->
      unless Regex.match?(@identifier, to_string(name)) do
        Effects.deny!(
          :db,
          "invalid SQL identifier #{inspect(to_string(name))} — table/column " <>
            "names must match [A-Za-z_][A-Za-z0-9_]* (never derive them from " <>
            "message payloads)"
        )
      end
    end)
  end

  @impl true
  def insert(%__MODULE__{allow: allow, repo: repo, returning: returning}, table, attrs) do
    scope = "#{table}:insert"
    attrs = Map.new(attrs)

    cond do
      scope not in allow ->
        Effects.deny!(:db, "scope #{scope} not in #{inspect(allow)}")

      is_nil(repo) ->
        Effects.deny!(
          :db,
          "no Ecto repo configured for #{inspect(__MODULE__)}; " <>
            "set config :bloccs, #{inspect(__MODULE__)}, repo: MyApp.Repo"
        )

      true ->
        check_identifiers!([table | Map.keys(attrs)])
        do_insert(repo, table, attrs, returning)
    end
  end

  defp do_insert(repo, table, row, returning) do
    returning =
      if is_map(returning),
        do: Map.get(returning, to_string(table), Map.get(returning, table)),
        else: returning

    row =
      Map.new(row, fn
        {k, v} when is_binary(k) -> {String.to_existing_atom(k), v}
        pair -> pair
      end)

    opts = if returning, do: [returning: returning], else: []

    case repo.insert_all(to_string(table), [row], opts) do
      {_count, [generated]} when is_map(generated) -> {:ok, Map.merge(row, generated)}
      {_count, _none} -> {:ok, row}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def get(%__MODULE__{} = cap, table, id), do: one(cap, table, %{"id" => id})

  def all(cap, table, filter, opts), do: read(cap, table, filter, opts)
  @impl true
  def all(%__MODULE__{} = cap, table, filter), do: read(cap, table, filter, :all)

  @impl true
  def one(%__MODULE__{} = cap, table, filter) do
    case read(cap, table, filter, :one) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:ok, nil}
      {:ok, _many} -> {:error, :multiple_results}
      {:error, _} = err -> err
    end
  end

  defp read(%__MODULE__{allow: allow, repo: repo}, table, filter, mode) do
    scope = "#{table}:read"

    cond do
      scope not in allow ->
        Effects.deny!(:db, "scope #{scope} not in #{inspect(allow)}")

      is_nil(repo) ->
        Effects.deny!(
          :db,
          "no Ecto repo configured for #{inspect(__MODULE__)}; " <>
            "set config :bloccs, #{inspect(__MODULE__)}, repo: MyApp.Repo"
        )

      true ->
        check_identifiers!([table | Enum.map(filter, fn {col, _} -> col end)])
        do_read(repo, table, filter, mode)
    end
  end

  defp do_read(repo, table, filter, mode) do
    {where, params} = build_where(repo, filter)
    # `:one` fetches up to two rows so the facade can flag a multi-row match.
    opts =
      case mode do
        :one -> [limit: 2]
        :all -> []
        list -> Keyword.validate!(list, [:limit, :order_by])
      end

    order =
      case opts[:order_by] do
        nil ->
          ""

        {field, dir} when dir in [:asc, :desc] ->
          check_identifiers!([field])
          ~s( ORDER BY "#{field}" #{String.upcase(to_string(dir))})
      end

    limit =
      order <>
        case opts[:limit] do
          nil -> ""
          n when is_integer(n) and n > 0 -> " LIMIT #{n}"
        end

    sql = ~s(SELECT * FROM "#{table}"#{where}#{limit})

    %{columns: cols, rows: rows} = repo.query!(sql, params)
    {:ok, Enum.map(rows, fn row -> Map.new(Enum.zip(cols, row)) end)}
  rescue
    e -> {:error, e}
  end

  defp build_where(_repo, filter) when map_size(filter) == 0, do: {"", []}

  defp build_where(repo, filter) do
    {non_null, nulls} = Enum.split_with(filter, fn {_, v} -> not is_nil(v) end)

    comparisons =
      for {{col, _}, i} <- Enum.with_index(non_null, 1),
          do: ~s("#{col}" = #{placeholder(repo, i)})

    is_null = for {col, _} <- nulls, do: ~s("#{col}" IS NULL)
    {" WHERE " <> Enum.join(comparisons ++ is_null, " AND "), Enum.map(non_null, &elem(&1, 1))}
  end

  @impl true
  def update(%__MODULE__{allow: allow, repo: repo}, table, id, changes) do
    cond do
      "#{table}:update" not in allow ->
        deny(:update, table, allow)

      is_nil(repo) ->
        deny_no_repo()

      true ->
        check_identifiers!([table | Enum.map(changes, fn {col, _} -> col end)])

        if map_size(changes) == 0,
          do: {:error, :empty_update},
          else: do_update(repo, table, id, changes)
    end
  end

  @impl true
  def delete(%__MODULE__{allow: allow, repo: repo}, table, id) do
    cond do
      "#{table}:delete" not in allow ->
        deny(:delete, table, allow)

      is_nil(repo) ->
        deny_no_repo()

      true ->
        check_identifiers!([table])
        do_delete(repo, table, id)
    end
  end

  @impl true
  def transaction(%__MODULE__{allow: []}, _),
    do: Effects.deny!(:db, "transaction requires a scope")

  def transaction(%__MODULE__{repo: nil}, _fun_or_ops), do: deny_no_repo()

  def transaction(%__MODULE__{repo: repo} = cap, fun_or_ops) do
    repo.transaction(fn ->
      case Bloccs.Effects.DB.Transaction.run_txn(cap, fun_or_ops) do
        {:ok, value} -> value
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  rescue
    e in Bloccs.Effects.Denied -> reraise e, __STACKTRACE__
    e -> {:error, e}
  end

  defp do_update(repo, table, id, changes) do
    {set_sql, set_params, next} = build_set(repo, changes)
    sql = ~s(UPDATE "#{table}" SET #{set_sql} WHERE "id" = #{placeholder(repo, next)})
    %{num_rows: count} = repo.query!(sql, set_params ++ [id])
    {:ok, count}
  rescue
    e -> {:error, e}
  end

  defp do_delete(repo, table, id) do
    sql = ~s(DELETE FROM "#{table}" WHERE "id" = #{placeholder(repo, 1)})
    %{num_rows: count} = repo.query!(sql, [id])
    {:ok, count}
  rescue
    e -> {:error, e}
  end

  # Build the `SET col = …` fragment, params, and the next placeholder index (for
  # the trailing `WHERE "id" = …`). A `{:inc, n}` value becomes `col = col + ?`.
  defp build_set(repo, changes) do
    {frags, params, next} =
      changes
      |> Enum.to_list()
      |> Enum.reduce({[], [], 1}, fn {col, val}, {frags, params, i} ->
        case val do
          {:inc, n} ->
            {frags ++ [~s("#{col}" = "#{col}" + #{placeholder(repo, i)})], params ++ [n], i + 1}

          literal ->
            {frags ++ [~s("#{col}" = #{placeholder(repo, i)})], params ++ [literal], i + 1}
        end
      end)

    {Enum.join(frags, ", "), params, next}
  end

  @spec deny(atom(), term(), [String.t()]) :: no_return()
  defp deny(action, table, allow),
    do: Effects.deny!(:db, "scope #{table}:#{action} not in #{inspect(allow)}")

  @spec deny_no_repo() :: no_return()
  defp deny_no_repo do
    Effects.deny!(
      :db,
      "no Ecto repo configured for #{inspect(__MODULE__)}; " <>
        "set config :bloccs, #{inspect(__MODULE__)}, repo: MyApp.Repo"
    )
  end

  defp placeholder(repo, i) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres -> "$#{i}"
      _ -> "?"
    end
  end
end
