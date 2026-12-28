defmodule Bloccs.Effects.HTTP.Req do
  @moduledoc """
  Real HTTP backend built on [Req](https://hexdocs.pm/req).

  Select it in production with:

      config :bloccs, :effect_backends, http: Bloccs.Effects.HTTP.Req

  The declared `[effects].http` allowlist is enforced by
  `Bloccs.Effects.HTTP.Allowlist` *before* any request leaves the VM — the same
  check the mock uses — so the capability guarantee is identical to test runs.
  A denied call raises `Bloccs.Effects.Denied` (caught by the runtime and turned
  into a failed message), matching the mock's behavior.

  Redirects are followed manually (Req's auto-redirect is disabled) so that
  **every hop is re-checked against the allowlist** — a declared host that
  redirects to an undeclared one (e.g. a cloud metadata address) is denied,
  not followed. At most 10 redirects are followed; beyond that the call
  resolves to `{:error, {:too_many_redirects, url}}`.

  Extra Req options (timeouts, a test adapter/plug, auth headers) can
  be supplied globally:

      config :bloccs, Bloccs.Effects.HTTP.Req, req_options: [receive_timeout: 5000]

  Responses with a 2xx status resolve to `{:ok, body}` (a decoded JSON object is
  a map); non-2xx resolves to `{:error, {:http_status, status, body}}`; a
  transport failure to `{:error, exception}`.
  """

  @behaviour Bloccs.Effects.HTTP

  alias Bloccs.Effects
  alias Bloccs.Effects.HTTP.Allowlist

  defstruct allow: [], methods: [], options: []

  @type t :: %__MODULE__{allow: [String.t()], methods: [String.t()], options: keyword()}

  @impl true
  def new(%{allow: allow, methods: methods}) do
    unless Code.ensure_loaded?(Req) do
      raise """
      Bloccs.Effects.HTTP.Req requires the optional :req dependency, which is not \
      available. Add it to your application's deps to use the real HTTP backend:

          {:req, "~> 0.5"}

      (or select a different http backend in config :bloccs, :effect_backends).
      """
    end

    %__MODULE__{allow: allow, methods: methods, options: configured_options()}
  end

  @impl true
  def post(%__MODULE__{} = cap, url, body), do: request(cap, "POST", url, json: body)

  @impl true
  def get(%__MODULE__{} = cap, url), do: request(cap, "GET", url, [])

  def request_with_headers(cap, method, url, body, headers) do
    opts =
      if method in [:get, :delete], do: [headers: headers], else: [headers: headers, json: body]

    request(cap, String.upcase(to_string(method)), url, opts)
  end

  @max_redirects 10
  @redirect_statuses [301, 302, 303, 307, 308]

  defp request(%__MODULE__{allow: allow, methods: methods, options: opts}, method, url, req_opts) do
    case Allowlist.check(allow, methods, method, url) do
      :ok ->
        run({allow, methods}, method, url, Keyword.merge(opts, req_opts), @max_redirects)

      {:deny, detail} ->
        Effects.deny!(:http, detail)
    end
  end

  # Req's built-in redirect step would follow a 302 to any host, silently
  # escaping the allowlist — so auto-redirect is forced off and each hop is
  # re-checked here before it is requested.
  defp run(decl, method, url, opts, redirects_left) do
    verb = method |> String.downcase() |> String.to_existing_atom()

    config = Application.get_env(:bloccs, __MODULE__, [])
    max = Keyword.get(config, :max_response_bytes, 2_000_000)
    opts = Keyword.merge(opts, redirect: false, retry: false)

    case transport(verb, url, opts, config, max) do
      {:ok, %{body: :too_large}} ->
        {:error, :response_too_large}

      {:ok, %{body: body}} when is_binary(body) and byte_size(body) > max ->
        {:error, :response_too_large}

      {:ok, %{status: status} = resp} when status in @redirect_statuses ->
        follow_redirect(decl, method, url, resp, opts, redirects_left)

      {:ok, %{status: status, body: body}} when status in 200..299 ->
        ok_body(body)

      {:ok, %{status: status, body: body}} ->
        {:error, {:http_status, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_redirect(_decl, _method, url, _resp, _opts, 0),
    do: {:error, {:too_many_redirects, url}}

  defp follow_redirect({allow, methods} = decl, method, url, resp, opts, redirects_left) do
    case location(resp) do
      nil ->
        {:error, {:http_status, resp.status, resp.body}}

      location ->
        next_url = url |> URI.merge(location) |> URI.to_string()
        {next_method, next_opts} = redirect_method(resp.status, method, opts)

        case Allowlist.check(allow, methods, next_method, next_url) do
          :ok ->
            a = URI.parse(url)
            b = URI.parse(next_url)

            if a.scheme == "https" and b.scheme != "https",
              do: Effects.deny!(:http, "redirect denied: scheme downgrade")

            next_opts =
              if {a.scheme, a.host, a.port} == {b.scheme, b.host, b.port},
                do: next_opts,
                else:
                  Keyword.drop(next_opts, [
                    :headers,
                    :auth,
                    :body,
                    :form,
                    :json,
                    :params,
                    :form_multipart
                  ])

            run(decl, next_method, next_url, next_opts, redirects_left - 1)

          {:deny, detail} ->
            Effects.deny!(:http, "redirect denied: #{detail}")
        end
    end
  end

  # 303 — and, per long-standing client behavior, 301/302 on a non-GET —
  # downgrade to a body-less GET; 307/308 preserve method and body.
  defp redirect_method(status, method, opts) when status in [301, 302, 303] and method != "GET",
    do: {"GET", Keyword.delete(opts, :json)}

  defp redirect_method(_status, method, opts), do: {method, opts}

  defp location(%{headers: headers}) do
    case Map.get(headers, "location") do
      [loc | _] -> loc
      loc when is_binary(loc) -> loc
      _ -> nil
    end
  end

  defp ok_body(body) when is_map(body), do: {:ok, body}
  defp ok_body(body), do: {:ok, %{"body" => body}}

  # Injected test transports do not open a socket. For Finch validate all
  # answers, then connect to a literal address with the original TLS hostname.
  defp transport(verb, url, opts, config, max) do
    if opts[:adapter] || opts[:plug] do
      apply(Req, verb, [url, opts])
    else
      uri = URI.parse(url)
      host = String.trim_trailing(uri.host, ".")

      addresses =
        for family <- [:inet, :inet6],
            {:ok, ips} <- [:inet.getaddrs(String.to_charlist(host), family)],
            ip <- ips,
            do: ip

      cond do
        addresses == [] ->
          {:error, :nxdomain}

        config[:allow_private] != true and not Enum.all?(addresses, &Allowlist.public?/1) ->
          Effects.deny!(:http, "private address denied")

        true ->
          ip = hd(addresses)
          dest = URI.to_string(%{uri | host: to_string(:inet.ntoa(ip)), authority: nil})

          authority =
            URI.to_string(%URI{scheme: uri.scheme, host: host, port: uri.port})
            |> String.split("://")
            |> List.last()

          headers = [{"host", authority} | Enum.to_list(opts[:headers] || [])]
          connect = Keyword.put(opts[:connect_options] || [], :hostname, host)

          stream = fn {:data, data}, {req, resp} ->
            body = resp.body || ""

            if byte_size(body) + byte_size(data) > max,
              do: {:halt, {req, %{resp | body: :too_large}}},
              else: {:cont, {req, %{resp | body: body <> data}}}
          end

          pinned =
            Keyword.merge(opts,
              connect_options: connect,
              headers: headers,
              inet6: tuple_size(ip) == 8,
              compressed: false,
              raw: true,
              into: stream
            )

          case apply(Req, verb, [dest, pinned]) do
            {:ok, %{body: body, status: status} = resp}
            when is_binary(body) and status in 200..299 ->
              case Jason.decode(body) do
                {:ok, decoded} -> {:ok, %{resp | body: decoded}}
                _ -> {:ok, resp}
              end

            result ->
              result
          end
      end
    end
  end

  defp configured_options do
    :bloccs
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:req_options, [])
  end
end
