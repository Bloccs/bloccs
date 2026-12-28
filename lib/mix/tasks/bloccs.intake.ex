defmodule Mix.Tasks.Bloccs.Intake do
  @moduledoc false
  def validate!(opts, rest) do
    if length(rest) != 1, do: Mix.raise("expected exactly one network path")
    if opts[:wait] && opts[:wait] < 0, do: Mix.raise("--wait must be non-negative")
  end

  def resolve(network, nil) do
    case Enum.min(network.expose.in, fn -> nil end) do
      {_, endpoint} ->
        endpoint

      nil ->
        wired = for edge <- network.edges, {dest, _} <- edge.to, into: MapSet.new(), do: dest

        case network.nodes
             |> Enum.reject(fn {id, _} -> MapSet.member?(wired, id) end)
             |> Enum.min(fn -> nil end) do
          nil -> Mix.raise("network has no intake")
          {id, n} -> {id, Map.keys(n.manifest.ports_in) |> Enum.min(fn -> :default end)}
        end
    end
  end

  def resolve(network, name) do
    case Enum.find(network.expose.in, fn {key, _} -> to_string(key) == name end) do
      {_, endpoint} -> endpoint
      nil -> Mix.raise("no exposed input port `#{name}` in network #{network.id}")
    end
  end
end
