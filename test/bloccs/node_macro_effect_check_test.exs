defmodule Bloccs.NodeMacroEffectCheckTest do
  @moduledoc """
  Confirms the compile-time AST walker in `Bloccs.Node` actually fires when
  an `effect_shell` references `ctx.effects.<axis>` for an axis that the
  manifest's `[effects]` block does not declare.

  Closes audit gap #1 from `docs/v0.1-audit.md` — the walker was
  real-but-unverified before this test landed.
  """

  use ExUnit.Case, async: false

  for fixture <- ["leaky_node", "leaky_node_renamed"] do
    test "rejects undeclared axes in #{fixture}" do
      path = Path.expand("../fixtures/#{unquote(fixture)}/impl.ex", __DIR__)
      assert_raise CompileError, ~r/effect db not declared/, fn -> Code.compile_file(path) end
    end
  end
end
