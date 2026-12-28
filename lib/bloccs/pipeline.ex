defmodule Bloccs.Pipeline do
  @moduledoc """
  Runtime helpers called from compiler-emitted Broadway pipelines.

  Centralizes the policy decisions the compiler doesn't need to know about
  (whether to schema-validate, what to do on mismatch) so they can change
  without re-running `mix bloccs.compile`.
  """

  alias Bloccs.{Schema, Manifest.Node, Manifest.Port}

  @typedoc "Reasons returned by validate_inbound/3 when validation fails."
  @type validation_error ::
          {:schema_mismatch, String.t(), [String.t()]}
          | {:unknown_port, atom()}
          | {:payload_not_map, term()}

  @doc """
  Validate a payload entering `port` against the schema declared on that
  port in the node's manifest.

  Missing schemas fail closed by default. A source without in-ports accepts
  its initial payload on the synthetic default port.
  """
  @spec validate_inbound(Node.t(), atom(), term(), Bloccs.Manifest.Schemas.t()) ::
          :ok | {:error, validation_error()}
  def validate_inbound(%Node{} = manifest, port, payload, schemas \\ %{}) do
    if enabled?() do
      do_validate(manifest, port, payload, schemas)
    else
      :ok
    end
  end

  @doc "Returns true when runtime inbound validation is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:bloccs, :validate_inbound, true)
  end

  def validate_outbound(%Node{ports_out: ports}, emits, schemas) do
    Enum.reduce_while(emits, :ok, fn {port, payload}, _ ->
      with {:ok, p} <- fetch_port(ports, port),
           :ok <- ensure_map(payload),
           :ok <- check_against_schema(p.schema, payload, schemas) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp do_validate(%Node{kind: :source, ports_in: ports}, :default, _, _)
       when map_size(ports) == 0,
       do: :ok

  defp do_validate(%Node{ports_in: ports}, port, payload, schemas) do
    with {:ok, %Port{schema: schema}} <- fetch_port(ports, port),
         :ok <- ensure_map(payload),
         :ok <- check_against_schema(schema, payload, schemas) do
      :ok
    end
  end

  defp fetch_port(ports, port) do
    case Map.fetch(ports, port) do
      {:ok, %Port{} = p} -> {:ok, p}
      :error -> {:error, {:unknown_port, port}}
    end
  end

  defp ensure_map(payload) when is_map(payload), do: :ok
  defp ensure_map(other), do: {:error, {:payload_not_map, other}}

  # A schema declared in a manifest (`schemas`) is used before the registry, so
  # a network checks against the shapes its own files declare.
  defp check_against_schema(schema, payload, schemas) do
    resolver = fn id ->
      case Map.fetch(schemas, id) do
        {:ok, fields} -> {:ok, fields}
        :error -> Schema.registry_fields(id)
      end
    end

    case resolver.(schema) do
      :error ->
        if require_schemas?() do
          {:error, {:schema_mismatch, schema, ["schema not registered"]}}
        else
          :ok
        end

      {:ok, fields} ->
        case Schema.validate_fields(fields, payload, resolver) do
          :ok -> :ok
          {:error, reasons} -> {:error, {:schema_mismatch, schema, reasons}}
        end
    end
  end

  defp require_schemas? do
    Application.get_env(:bloccs, :require_schemas, true)
  end
end
