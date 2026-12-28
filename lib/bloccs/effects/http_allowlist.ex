defmodule Bloccs.Effects.HTTP.Allowlist do
  @moduledoc """
  Shared host/method allowlist enforcement for HTTP backends.

  Both the mock and the real (`Req`) backend run this *before* any I/O, so the
  capability guarantee — a node can only reach hosts/methods it declared in
  `[effects].http` — holds identically regardless of backend.
  """

  @doc """
  Check a `method` + `url` against the declared `allow` hosts and `methods`.
  Returns `:ok` or `{:deny, detail}` with a human-readable reason.
  """
  @spec check([String.t()], [String.t()], String.t(), String.t()) :: :ok | {:deny, String.t()}
  def check(allow, methods, method, url) do
    cond do
      not method_allowed?(methods, method) ->
        {:deny, "method #{method} not in declared methods #{inspect(methods)}"}

      not host_allowed?(allow, url) ->
        {:deny, "destination not in declared allowlist"}

      true ->
        :ok
    end
  end

  defp method_allowed?(methods, method),
    do: Enum.any?(methods, &(String.upcase(&1) == String.upcase(method)))

  defp host_allowed?(allow, url) when is_binary(url) do
    with false <- String.contains?(url, ["\\", "\r", "\n", "\t", " "]),
         {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: nil}}
         when scheme in ["https", "http"] and is_binary(host) and host != "" and port in 1..65535 <-
           URI.new(url) do
      host = canonical(host)

      Enum.any?(allow, fn entry ->
        case URI.new("#{scheme}://#{entry}") do
          {:ok, %URI{host: h, port: ^port, userinfo: nil, path: nil, fragment: nil, query: nil}}
          when is_binary(h) ->
            canonical(h) == host

          _ ->
            false
        end
      end)
    else
      _ -> false
    end
  end

  defp host_allowed?(_, _), do: false

  defp canonical(host) do
    host = host |> String.downcase() |> String.trim_trailing(".")

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> ip
      _ -> host
    end
  end

  @doc false
  def public?({a, _, _, _}) when a in [0, 10, 127] or a >= 224, do: false
  def public?({100, b, _, _}) when b in 64..127, do: false
  def public?({169, 254, _, _}), do: false
  def public?({172, b, _, _}) when b in 16..31, do: false
  def public?({192, b, _, _}) when b in [0, 168], do: false
  def public?({198, b, _, _}) when b in [18, 19], do: false
  def public?({_, _, _, _}), do: true

  def public?({a, _, _, _, _, _, _, _}) when a in 0x2000..0x3FFF and a not in [0x2001, 0x2002],
    do: true

  def public?(_), do: false
end
