# Architecture

Bloccs compiles typed dataflow networks into OTP supervision trees. The [migration guide](hardening.md) shows how to build a release.

## Build path

1. `Bloccs.Parser` reads trusted TOML files and expands referenced nodes and subgraphs. `Bloccs.Generics` binds structural port requirements at each use.
2. `Bloccs.Validator` checks contracts, schema references, edges, graph order and generated names. The compiler compares the network with each implementation module's embedded manifest.
3. `Bloccs.Compiler` emits pipeline modules and a supervisor under the build directory. The Mix compiler writes BEAMs into the application's compile path and records their names for cleanup. An explicit source export is optional.
4. `use Bloccs.Node` checks contracts and syntax during compilation. `mix bloccs.lint` follows calls through compiled application helpers. The runtime binds capabilities to the executing process and verifies each facade call against the bound backend and scope. These checks depend on trusted adapters, code and build inputs. They cannot sandbox arbitrary BEAM code.

## Runtime path

The application starts registries, task supervisors, idempotency tracking, routing, joins and reply collection. Each running network registers its identity and owns a supervision tree of Broadway pipelines. `Bloccs.Producer` admits work before GenStage supplies it to processors under demand. Set explicit port buffers for bounded intake.

`Bloccs.Runtime` validates inputs, runs the declared stages and checks output ports and payloads. Timed work runs in supervised unlinked tasks. Batch nodes collect messages and joins correlate arrivals by key. `Bloccs.Router` looks up downstream destinations and dispatches messages with lineage. Sinks can observe outputs. `Bloccs.Collector` correlates requests by network and trace.

## Delivery contract

- Admission means a producer accepted the message. A caller timeout after admission does not cancel external work.
- A successful reply confirms the reply node's result and required dispatch admissions. Downstream processing can still fail. A fan-out can partially succeed.
- Treat an effectful timeout as an unknown outcome. Reconcile it before replay. Return explicit, safe retry tags from adapters and restrict retry policies to those tags. Use durable external idempotency keys and an outbox for operations that must survive restarts.
- Queues, timers, joins and deduplication are in memory. Delivery is best effort. Monitor producer backpressure and lost enqueues, dispatch errors, join timeouts, and request outcomes.

## Observability

Telemetry carries stage lifecycles and edge traversals. `Bloccs.Trace` records bounded structural events and detaches when the owner exits. Payload capture defaults to off. The dashboard maintains local rate buckets and a bounded latency sample, then publishes snapshots to local subscribers. Its counts describe observed stage executions. Under overload the dashboard can shed events independently of message delivery.
