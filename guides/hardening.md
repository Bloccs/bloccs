# Migrating to Bloccs 0.14

Upgrade core and the dashboard together. Preserve your previous lockfile, manifests, configuration and release archive. Stop intake and drain work before replacing a running network. In-memory messages, pending joins, replies, retries and deduplication entries can disappear on restart.

## Move contracts into the build

Use trusted, version-controlled manifests. Parsing creates atoms and compilation loads application code. Never expose these tools as an upload service. Use lowercase identifiers such as `order_source`, avoid names that generate the same module and remove unsupported placement directives.

Replace implicit schema names with concrete definitions in the network or node, or register them before validation. For example, a previously unchecked `Order@1` port now needs a definition such as

```toml
[schemas."Order@1"]
id = "string"
items = ["string"]
```

Versions start at 1. Required fields must exist with the declared types. Send one representation of each key. A payload containing both `:id` and `"id"` is ambiguous. Supply maps on declared output ports, including terminal and reply ports. Replace an emit on `:done` with one on `:out` if `out` is the only declared port. Validate every definition and every nested reference.

To reuse a pass-through node, define a smaller `Keyed@1` with `id = "string"` and bind a generic input to an upstream concrete port.

```toml
[ports.in]
in = { schema = "$T", requires = "Keyed@1" }
[ports.out]
out = { schema = "$T" }
```

The output retains the full input type. Supply every field required by that type.

## Separate computation and I/O

Keep at least one arity-two function in `[contract]`. A pure core returns `{:ok, intermediate}` or `{:error, reason}`. With one output and no shell, return `{:ok, payload_map}`. A shell alone receives the original input. With both stages it receives the intermediate value. Pure code has no bound effects or receipt timestamp.

Use `Map.fetch!(order, :id)` instead of `order.id` for payload fields. The linter restricts ambiguous zero-argument dot access to context and effect fields.

Replace `Application.fetch_env!(:my_app, :region)` in the node with `ctx.config["region"]`. Set each instance independently in the network.

```toml
[nodes]
east = { use = "../nodes/route.bloccs", config = { region = "east" } }
west = { use = "../nodes/route.bloccs", config = { region = "west" } }
```

Configuration becomes part of the generated code. Keep credentials in host-managed adapters. Declare effects in the node and call the facade from its shell.

```toml
[effects]
http = { allow = ["api.example.com"], methods = ["GET", "PUT", "PATCH", "DELETE"] }
db = { allow = ["orders:read"] }
log = "info"
```

- Use `Bloccs.Effects.HTTP.get(ctx.effects.http, url, [{"accept", "application/json"}])`. Include a non-default port in the allowlist. The Req adapter denies private addresses by default. For a host dedicated to trusted private services, `config :bloccs, Bloccs.Effects.HTTP.Req, allow_private: true, max_response_bytes: 2_000_000` opts the entire adapter into private access. Restrict network egress independently.
- Use `Bloccs.Effects.DB.all(ctx.effects.db, :orders, %{}, order_by: {:id, :asc}, limit: 20)`. String column names must have existing atom equivalents. Configure Ecto insert results per table with `returning: %{orders: [:id]}`.
- Replace direct logging with `Bloccs.Effects.Log.write(ctx.effects.log, %{id: id})`. Set `config :bloccs, :inspect, redact: [:authorization, :password, :token], max_bytes: 512`. Log only necessary fields. Payload inspection is a separate opt-in.
- Run `mix bloccs.lint` in CI. Review every `[lint]` exception and helper without debug information. Exceptions do not grant runtime capabilities. Treat all code in the VM as trusted.

## Build and deploy

Use `{:bloccs, "~> 0.14.0"}` and, for Phoenix hosts, `{:bloccs_web, "~> 0.5.0"}`. In `project/0` place the compiler before `:app` so the generated BEAMs enter the release.

```elixir
compilers = Mix.compilers()
index = Enum.find_index(compilers, &(&1 == :app))
# Include this entry in the existing project keyword list.
[compilers: List.insert_at(compilers, index, :bloccs)]
```

The compiler reads `networks/*.bloccs` or the project's `:bloccs_networks` list. Supervise the generated module, for example `Bloccs.Compiled.Hello.Supervisor`. Remove any startup dependency on Mix or the source tree. To review generated source separately, run `mix bloccs.compile networks/hello.bloccs --dest review/hello`. Give each network its own export directory outside the app's compilation paths.

Run `mix compile`, `mix bloccs.lint`, `mix test` and `MIX_ENV=prod mix release`. Boot the assembled release and exercise a real input and expected output. Mount the dashboard behind authentication and test panel permissions, recording and export. Check the [delivery contract](ARCHITECTURE.md) before enabling retries. If rollback is necessary, drain intake again and restore the compatible archive and configuration together. Reconcile uncertain operations against the external system before resubmitting.
