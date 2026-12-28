defmodule Bloccs.Node do
  @moduledoc """
  `use Bloccs.Node, manifest: "path/to/node.bloccs"`

  Reads the manifest at compile time, validates it, confirms the
  `pure_core` / `effect_shell` functions exist with the right arity, and
  exposes the parsed manifest via `__bloccs_manifest__/0`.

  ## Compile-time effect checks

  After compilation finishes, the macro walks the `pure_core` and `effect_shell`
  bodies and enforces two things:

  - **Undeclared-axis use** — a `ctx.effects.X.*` access for an axis `X` not
    declared in `[effects]` fails compilation under enforcement. Runtime dispatch
    also raises `Bloccs.Effects.Denied` for an unbound capability.
  - **Capability linting** (`Bloccs.Node.EffectLint`) — a node body that reaches
    the world outside the declared-capability facade (direct `File.write!`,
    `System.cmd`, `Req.get`, `spawn`, dynamic dispatch, …) is a **compile error**,
    so the facade is the only legal path to IO. A node may opt out with
    `[lint] effects = "off"`, which downgrades the error to a loud warning.

  ## Example

      defmodule MyApp.Enrich do
        use Bloccs.Node, manifest: "nodes/enrich.bloccs"

        def transform(event, ctx), do: ...
        def execute(event, ctx), do: ...
      end
  """

  alias Bloccs.{Parser, Validator}

  @known_effect_axes [:http, :db, :time, :random, :log]

  defmacro __using__(opts) do
    manifest_path = Keyword.fetch!(opts, :manifest)
    caller_file = __CALLER__.file
    base_dir = Path.dirname(caller_file)
    resolved = Path.expand(manifest_path, base_dir)

    case Parser.parse_node(resolved) do
      {:ok, manifest} ->
        case Validator.validate_node(manifest, require_schemas: false) do
          :ok ->
            emit_unwired_field_warnings(manifest, __CALLER__)
            emit_node_module(manifest, resolved)

          {:error, issues} ->
            raise CompileError,
              file: caller_file,
              description:
                "bloccs node manifest #{resolved} failed validation:\n" <>
                  format_issues(issues)
        end

      {:error, errs} ->
        raise CompileError,
          file: caller_file,
          description:
            "bloccs node manifest #{resolved} could not be parsed:\n" <>
              format_parser_errors(errs)
    end
  end

  defp emit_node_module(manifest, resolved_path) do
    pure = manifest.contract.pure_core
    shell = manifest.contract.effect_shell
    declared_axes = Bloccs.Manifest.Effects.declared(manifest.effects)

    quote do
      @bloccs_manifest unquote(Macro.escape(manifest))
      @bloccs_manifest_path unquote(resolved_path)
      @bloccs_declared_effects unquote(declared_axes)
      @external_resource unquote(resolved_path)

      @doc "Return the parsed manifest backing this node."
      @spec __bloccs_manifest__() :: Bloccs.Manifest.Node.t()
      def __bloccs_manifest__, do: @bloccs_manifest

      @doc "Return the absolute path of the manifest file."
      @spec __bloccs_manifest_path__() :: String.t()
      def __bloccs_manifest_path__, do: @bloccs_manifest_path

      @doc "Return the list of effect axes declared in `[effects]`."
      def __bloccs_declared_effects__, do: @bloccs_declared_effects

      @after_compile {Bloccs.Node, :__check_contract__}

      unquote(verify_function_refs(pure, shell))
    end
  end

  defp verify_function_refs(pure, shell) do
    quote do
      @doc false
      def __bloccs_pure_core_ref__, do: unquote(Macro.escape(pure))
      @doc false
      def __bloccs_effect_shell_ref__, do: unquote(Macro.escape(shell))
    end
  end

  @doc false
  def __check_contract__(env, _bytecode) do
    manifest = env.module.__bloccs_manifest__()
    pure = manifest.contract.pure_core
    shell = manifest.contract.effect_shell

    for {ref, kind} <- [{pure, :pure_core}, {shell, :effect_shell}], ref != nil do
      Code.ensure_loaded?(ref.module)

      unless function_exported?(ref.module, ref.function, ref.arity) do
        raise CompileError,
          file: env.file,
          description:
            "#{kind} function #{inspect(ref.module)}.#{ref.function}/#{ref.arity} is not defined"
      end

      if ref.module == env.module do
        bodies = clauses(env.module, [{ref.function, ref.arity}], MapSet.new(), [])
        declared = Bloccs.Manifest.Effects.declared(manifest.effects)

        _ =
          if kind == :effect_shell and (manifest.lint == nil or manifest.lint.enforce) do
            for axis <- @known_effect_axes -- declared, effect_axis_referenced?(bodies, axis) do
              raise CompileError,
                file: env.file,
                description: "effect #{axis} not declared in [effects]"
            end
          end

        Bloccs.Node.EffectLint.lint(env, kind, bodies, manifest.lint, declared)
      end
    end
  end

  defp clauses(_, [], _, acc), do: acc

  defp clauses(mod, [key | rest], seen, acc) do
    if MapSet.member?(seen, key) do
      clauses(mod, rest, seen, acc)
    else
      seen = MapSet.put(seen, key)

      case Module.get_definition(mod, key) do
        {:v1, _, _, defs} ->
          bodies = for {_, _, _, body} <- defs, do: body

          {_, more} =
            Macro.prewalk(bodies, rest, fn
              {:&, _, [{:/, _, [{name, _, _}, arity]}]} = node, q when is_atom(name) ->
                {node, [{name, arity} | q]}

              {name, _, args} = node, q when is_atom(name) and is_list(args) ->
                {node, [{name, length(args)} | q]}

              node, q ->
                {node, q}
            end)

          clauses(mod, more, seen, bodies ++ acc)

        _ ->
          clauses(mod, rest, seen, acc)
      end
    end
  end

  # A plain Macro.prewalk over the clause AST — no external dependency, so
  # the check runs identically when bloccs is a dependency of a downstream
  # app (it previously relied on dev/test-only ExAST and silently no-op'd
  # everywhere else). Matches the property-access chain `<var>.effects.<axis>`
  # for any variable name.
  defp effect_axis_referenced?(bodies, axis) do
    Enum.any?(bodies, fn body ->
      {_ast, found?} =
        Macro.prewalk(body, false, fn
          {{:., _, [{{:., _, [{var, _, var_ctx}, :effects]}, _, []}, ^axis]}, _, _} = node, _acc
          when is_atom(var) and is_atom(var_ctx) ->
            {node, true}

          node, acc ->
            {node, acc}
        end)

      found?
    end)
  end

  defp emit_unwired_field_warnings(manifest, env) do
    case Validator.warnings(manifest) do
      [] ->
        :ok

      warnings ->
        summary =
          "bloccs node `#{manifest.id}` declares fields not yet wired into the v0.1 runtime:\n" <>
            (warnings
             |> Enum.map(fn %Bloccs.Validator.Issue{scope: s} -> "  - #{s}" end)
             |> Enum.join("\n")) <>
            "\nDeclared values are parsed but ignored. See docs/v0.1-audit.md."

        IO.warn(summary, env)
    end
  end

  defp format_issues(issues) do
    issues
    |> Enum.map(fn %Bloccs.Validator.Issue{scope: s, message: m} ->
      "  - #{s || ""}: #{m}"
    end)
    |> Enum.join("\n")
  end

  defp format_parser_errors(errs) do
    errs
    |> Enum.map(fn %Bloccs.Parser.Error{section: s, message: m} ->
      "  - #{s || ""}: #{m}"
    end)
    |> Enum.join("\n")
  end
end
