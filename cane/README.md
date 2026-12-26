# cane

Cane is a Gleam component runtime built on a layered lifecycle state machine and a distributed symbol-table environment.

- A component is a BEAM process with its own lifecycle phase (`Inactive`, `Loading`, `Active`, `Unloading`), effect iterator, local `SymbolTable`, committed dependency providers, and undo stack.
- A symbol table entry is a dynamic-language-style binding: symbol identifier (`Key`) -> `Binding(value, operations)`. Each component actor owns its local `SymbolTable`; the global/distributed symbol table is realized across component actors.
- The core actor owns global scheduling (`Stable` / `Unstable`), the component registry, and a `ProviderIndex` for routing, claims, and published providers. `ProviderIndex` is scheduling infrastructure, not the symbol table itself.
- Binding values and operation handlers exist only in the provider component's local `SymbolTable`; other components resolve provider ids through their committed dependency providers and call into the provider mailbox directly.
- A component's `committed_dependency_providers` (captured when loading starts) is compared with the environment's `current_dependency_providers` for its declared dependency keys; a mismatch stops the component so it can reload against the new provider mapping.

## Key API

- `cane.start()` / `cane.start_supervised()` start the runtime core.
- `core.insert(core, parent, schema)` adds a component and settles to a stable state.
- `core.retire(core, id)` marks a component and its descendants retired, then settles.
- `core.replace(core, old_id, schema)` retires the old provider to quiescence and inserts the replacement to quiescence. The replacement keeps the old component's parent pointer; if that parent disappeared, replace fails with the parent error instead of inserting the replacement as a root.
- `core.settle(core)` waits until the core has converged and returns the errors accumulated since the previous reply. Convergence itself is driven by the core from client mutations, component events, and crashes; `settle` never advances the state machine on its own.
- `core.lookup(core, caller, key)` resolves `key` within the caller component's schema namespace and reads the published provider value.
- `cane/key` defines `Key`, opaque `Namespace`, `ScopedKey`, `KeySchema`, and their validation/scoping helpers.
- `cane/component/symbol_table` defines `Value` (`Dynamic`), the `OperationArg` and `OperationOutcome` aliases that keep the handler's dynamics distinct, `OperationHandler`, `Binding(value, operations)`, and the opaque local `SymbolTable` environment with `empty`, `bind`, `unbind`, `get`, `value`, `has_key`, `keys`, `rebind_value`, and `call`.
- `cane/provider_index` defines the generic `ProviderIndex(provider)` for provider claims, publications, resolution, and withdrawal, plus the `DependencyProviders(provider)` mapping alias (`Dict(Key, provider)` from declared dependency keys to provider component ids).
- `eff.schema(name, effect)` starts a `SchemaBuilder`; pipe through `in_namespace`, `required`, `optional`, `provides`, `on_event`, and `operation`, then finish with `build`.
- `eff.EffectOp` is the flattened effect result with `Provide`, `Call`, `Instantiate`, `RunCustom`, `Done`, and `Abort`. `eff.EffectFeedback` carries `Nothing`, `Value`, `Component`, `Custom`, and `Unavailable(reason)`; `eff.Undo` records `RemoveOwnBinding`, `RestoreProviderValue`, `RetireChild`, and `CustomUndo` on a LIFO stack.
- `eff.provide` and `eff.decode_outcome` are the typed key helpers.
- `cane/component/id` defines opaque `ComponentId` and opaque `Generator`. Ids are allocated only by the runtime through `env.allocate_id` / `env.insert_component` (used by `core.insert` and `ComponentRequestedChildInstantiation`); standalone actors and tests use an isolated `id.new_generator()` plus `id.allocate`. There is no `Int` <-> `ComponentId` conversion. Compare ids with `==`, sort with `id.compare`, and use `id.format` for display only (never parse it back).

## Writing components

`cane/component/schema` is the user-side declaration layer: it assembles a `ComponentSchema` from `KeySchema` contracts and delegates every field to the kernel `eff.schema` builder. `cs.start(body)` registers a coroutine body of type `fn(yield.Handle) -> Nil`; a builder without `start` completes immediately with `eff.Done`.

`cane/component/yield` gives the component body coroutine shape:

- The body is an ordinary Gleam function: use `case`, recursion, and higher-order helpers freely.
- `yield(handle, fn() { op })` takes a lazy thunk, evaluates it in the body worker process, hands the kernel exactly one `eff.EffectOp`, and returns the kernel feedback.
- Returning normally from the body is an implicit `eff.Done`. After a terminal `eff.Done` or `eff.Abort` op, `yield` never returns because the worker stops itself.
- `yield` has no undo parameter. Put author compensation for a custom op inside its `eff.RunCustom` closure using `eff.register_undo(fn() -> Nil)`; the closure sees the effect result and runs only if that custom op was committed. Calling `eff.register_undo` directly in the body is ineffective, because the undo stack is collected only from the `RunCustom` worker.
- `Provide`, `Call`, and `Instantiate` are inverted automatically by the kernel; authors only register compensation for their own `RunCustom` effects.
- Timeouts are fixed constants: a step must arrive within `step_timeout_ms` (3000 ms), kernel feedback within `feedback_timeout_ms` (30000 ms), and worker startup within `handshake_timeout_ms` (5000 ms). In steady state each component keeps one process resident, its actor; during `Loading` it runs up to four more, the body worker and that worker's `spawn_custom` coordinator plus the coordinator and worker of the `RunCustom` step currently in flight. Every `spawn_custom` pair exits as soon as its task reports, and once the body returns or terminates the body worker is killed and its coordinator exits.
- The undo stack lives in the component actor; if that actor itself crashes, the undo stack is lost. A body worker blocked inside `yield` waiting for kernel feedback exits when its feedback timeout elapses, but a worker busy in author code or stuck there is not linked to the component actor and nothing reclaims it, so it can outlive the crashed component indefinitely. This is a known limitation.
- `cs.read(respond)` keeps the binding value and returns `respond`'s outcome; `cs.write(update)` replaces the binding value.

### Minimal example

```gleam
import cane/component/schema as cs
import cane/core
import cane/effect as eff
import cane/key
import cane/component/yield.{type Handle, yield}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{None, Some}

fn decode_string(value: Dynamic) -> Result(String, String) {
  case decode.run(value, decode.string) {
    Ok(text) -> Ok(text)
    Error(_) -> Error("expected string")
  }
}

pub fn main() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(greeting) =
    key.key_schema(key.default_namespace(), "greeting", ["get"])

  let provider =
    cs.new("greeter")
    |> cs.provides([greeting])
    |> cs.start(fn(handle: Handle) {
      let _ = yield(handle, fn() { eff.provide(greeting, "hello") })
      Nil
    })
    |> cs.build()

  let assert Ok(inserted) = core.insert(runtime, None, provider)
  assert inserted.errors == []
  let assert Ok(found) = core.lookup(runtime, inserted.value, greeting.name)
  let assert Some(value) = found.value
  let assert Ok("hello") = decode_string(value)
  Nil
}
```

## Optional dependencies, events, and `Peer`

- `cs.required(builder, schemas)` and `cs.optional(builder, schemas)` (and the underlying `eff.required` / `eff.optional`) append dependency keys; repeated calls accumulate instead of replacing earlier declarations.
- A missing required dependency keeps the component `Inactive`; a missing optional dependency does not block startup or core functionality. Required dependency provider changes still unload and reload the dependent; optional dependency provider changes are hot notifications that do not reload the component.
- `cs.on_event(builder, handler)` registers `fn(peer.Event) -> Nil`. `peer.Event` is `DependencyAdded(key, peer)` or `DependencyRemoved(key)`. On activation the handler receives `DependencyAdded` for each resolved dependency (required and optional, in key order); a missing optional dependency produces no event. Later provider appearance, disappearance, or replacement emits the matching added/removed events without unloading the component.
- The event handler runs synchronously inside the component actor, wrapped in `process.guard`; a panic unloads the component with `CustomFailed` and a readable reason. It cannot `yield` ops, provide new keys, instantiate, or retire components, and must not call back into its own component.
- `peer.Peer` is the narrow capability handed to the handler: `peer.call(peer, key, op, arg)` invokes a schema-declared operation on the dependency provider directly and returns `Result(OperationOutcome, String)`. `peer.new` is public so the kernel and other BEAM code can build peers.
- Optional dependency calls are recoverable: when the provider is missing, unresponsive, or the handler returns `Error(reason)`, the body receives `eff.Unavailable(reason)` and keeps advancing; required dependency call failures still unload the component with `CallProviderMissing` or `CallFailed`.
- BEAM has no enforced private/public API isolation: any BEAM-language code can call functions directly or send arbitrary messages to a component mailbox. The operations declared in the schema are the component's public API contract, and `Peer` is a supported typed entry point, not a security boundary. Undeclared call paths are undefined behavior and are not defended against.

## Symbol table environment

Each component actor owns a local `SymbolTable`. It is a dynamic-language-style environment mapping symbol identifiers to bindings:

- `Binding(value, operations)` pairs the current bound value with the handlers defined for that symbol. Identifier metadata lives in `key` (`KeySchema` / `ScopedKey`); the binding holds the current value and operation handlers.
- `symbol_table.bind(table, key, value, operations)` inserts a binding and rejects duplicate keys.
- `symbol_table.get(table, key)` returns the `Binding`; `symbol_table.value(table, key)` returns the current value. `has_key` and `keys` inspect the environment; `keys` returns an arbitrary list, so callers sort when order matters.
- `symbol_table.call(table, key, op, arg)` looks up the binding and its per-operation handler, invokes `handler(arg, Some(current_value))`, and returns the updated table, `Some(previous_value)`, and the outcome. Missing bindings, unknown operations, and handler errors are explicit `Error` values. Handler panics are not caught and still crash the provider actor.
- `symbol_table.rebind_value(table, key, value)` replaces an existing binding's value and keeps its operations, reporting a missing binding as an explicit error. Removal is `symbol_table.unbind(table, key)`.
- `symbol_table.unbind(table, key)` removes a binding.

`ProviderIndex(provider)` in `cane/provider_index` tracks claims, published providers, and dependency resolution by `ScopedKey`. It is routing/claims scheduling infrastructure and never stores bindings. `Env` owns the component registry and `ProviderIndex`; binding values and operations live in each component's local `SymbolTable`.

## Namespace

Every `ComponentSchema` carries an opaque `Namespace`. Registry providers, claims, dependency resolution, dependency-provider maps, lookup, and publication checks are partitioned by `(Namespace, Key)`, and `ProviderIndex` maps keys by `ScopedKey(namespace, key)`.

- `key.default_namespace()` returns the built-in `Default` scope; `key.named_namespace(name)` trims the name and rejects empty/whitespace-only names and the reserved name `"default"`, returning a `Result`.
- `key.namespace_label(default_namespace())` displays `"default"`; labels are for display only and never used as scope identity.
- `eff.schema` starts in `key.default_namespace()`; `eff.in_namespace(builder, namespace)` selects an explicit scope.
- Components resolve their `deps`, `provides`, and `Call` keys within their own schema namespace.
- `core.lookup(core, caller, key)` resolves within the caller's namespace.
- The same key can be `Active` simultaneously in different namespaces without colliding or cross-resolving. Claims remain exclusive per `(Namespace, Key)`: a conflicting provider in the same namespace waits `Inactive` until the current provider leaves.
- Instantiated children use their own schema namespace; the parent pointer remains id-based.

## Schema builder

`eff.schema(name, effect)` returns an opaque `SchemaBuilder` with default namespace, no deps, no provides, and no operations:

- `eff.in_namespace(builder, namespace)` sets the schema namespace.
- `eff.required(builder, keys)` and `eff.optional(builder, keys)` append `Required` / `Optional` dependency entries to `ComponentSchema.deps`.
- `eff.provides(builder, keys)` declares provided keys.
- `eff.on_event(builder, handler)` registers the dependency event handler stored in `ComponentSchema.on_event`.
- `eff.operation(builder, key, op, handler)` registers one handler per `(key, op)`.
- `eff.build(builder)` produces the immutable `ComponentSchema`; `ComponentSchema.effect` is `fn() -> Effect`, `ComponentSchema.deps` is `List(Dependency)`, `ComponentSchema.on_event` is `Option(fn(peer.Event) -> Nil)`, and `ComponentSchema.operations` is `Dict(Key, Dict(String, OperationHandler))`. `Provide` binds the value with the operations declared for that key.

## Typed key helpers

`cane/key` defines `KeySchema(namespace, name, ops)`, constructed with `key.key_schema(namespace, name, ops) -> Result(KeySchema, String)`; it rejects empty or whitespace-only key names.

- `eff.provide(key_schema, value)` encodes a typed value as `Provide(key, value)`. The op carries only the key and publishes in the component schema's namespace, so align the builder with `eff.in_namespace(builder, key_schema.namespace)` and `eff.provides(builder, [key_schema.name])`.
- Decoding a stored `Value` simply calls the user's decoder.
- `eff.decode_outcome(decoder, feedback)` decodes only `EffectFeedback::Value`; `EffectFeedback::Unavailable(reason)` surfaces its reason, while `EffectFeedback::Custom`, `EffectFeedback::Component`, and `EffectFeedback::Nothing` are errors, so side-effect results are never mistaken for key values.

The kernel does not interpret key semantics. An `OperationHandler` (defined in `cane/component/symbol_table`) is `fn(OperationArg, Option(Value)) -> Result(#(Value, OperationOutcome), String)`: it receives the operation argument and the current binding value, and returns the new binding value plus an outcome that is fed back to the caller and never stored as a key value. `OperationArg` and `OperationOutcome` are aliases of `Dynamic` that mark intent, so the argument, the bound value, and the caller's outcome are never interchangeable. `eff.Call(key, op, arg)` selects the handler from the provider's local binding by key then op; missing keys, bindings, or handlers surface explicit call errors.

## Replacement and dependent reactivation

`core.replace(core, old_id, schema)` is the production replacement flow: retire the old provider and settle, then insert the replacement and settle. Dependents of the old provider unload during the retirement settle, then reactivate after the new provider becomes `Active` and re-run their effects against the new value.

## Custom ops and failure semantics

- `Custom = fn() -> Dynamic` runs in a separate OTP worker process; its return value comes back as `EffectFeedback::Custom(Dynamic)` and is never treated as a key value. A closure can call `eff.register_undo(fn() -> Nil)` to append compensations to the component undo stack (LIFO); registered compensations are preserved even if the closure raises.
- Foreign `Call` ops wait up to 1 second (`call_timeout_ms`). A provider DOWN or timeout becomes an explicit error instead of a hung call. On timeout the caller reports the provider unresponsive, the core terminates it through the OTP monitor/DOWN crash path, the provider's local `SymbolTable` (including any late write) is discarded, required dependents unload, and optional dependents continue with `eff.Unavailable("timeout")`.
- A missing optional dependency or a failing optional dependency handler feeds `eff.Unavailable(reason)` back to the caller body and the component keeps advancing; the same failures on required or undeclared dependencies unload the caller with `CallProviderMissing` or `CallFailed`.
- Core queries (`ComponentRequestedCurrentDependencyProviders`, provider-handle lookup) use safe calls; a core failure surfaces `CoreUnavailable` and unloads the caller rather than crashing the component actor.

## Example

`cane_example/` is a separate consumer package that depends on `cane = { path = "../cane" }`. It bootstraps a small multi-tenant log service. Per tenant it loads a layered configuration (built-in defaults, then system, user, and project files that override earlier layers and record which layer won), creates the log directory and log file, and publishes the contracts other components call. Component bodies only initialize and register cleanup; steady-state behaviour runs through the peer event loop (`on_event` plus `peer.call`) and operation handlers.

Run it from that directory:

```sh
gleam run
gleam test
```

The run is deterministic, exits with status `0`, and prints the final workspace tree after `=== multi-tenant log service bootstrap complete ===`. Its stages exercise typed key contracts, provider plus dependent `Call`, dynamic `Instantiate`, namespace isolation, `core.replace` with dependent reload, optional dependencies that appear, disappear, and fail, initialization failure that unwinds acquired filesystem resources in reverse commit order, and configuration override provenance. `cane_example/README.md` has the module map, the configuration layers, and the output legend.

## Development

Run these commands from `cane/`:

```sh
gleam deps download
gleam format src test
gleam format --check src test
gleam build
gleam test
sh scripts/check_gate.sh
```

Project layout, in the spirit of the Gleam stdlib (one important type plus its operations per module, companion modules only for distinct important types):

- `cane/key`: symbol identity and contracts — `Key`, opaque `Namespace`, `ScopedKey`, `KeySchema`, validation and scoping helpers.
- `cane/component/symbol_table`: local dynamic-language-style environment — `Value`, `OperationHandler`, `Binding(value, operations)`, and opaque `SymbolTable` with its environment operations.
- `cane/provider_index`: distributed routing and claims index — opaque `ProviderIndex(provider)`, `DependencyProviders(provider)`, claims/publication/resolution/withdrawal.
- `cane/component/id`: opaque component identity — `ComponentId`, opaque `Generator`, `new_generator`, `allocate`, `compare`, `format`; runtime-owned allocation with no integer conversion.
- `cane/effect`: effect protocol and schema builder — `Effect`, `EffectOp`, `EffectFeedback` (including `Unavailable`), `Undo`, `Dependency` (`Required` / `Optional`), `ComponentSchema`, `SchemaBuilder`, `advance`, `provide`, `decode_outcome`, `register_undo`.
- `cane/component/peer`: narrow call capability — opaque `Peer` with `new` and `call`, plus `Event` (`DependencyAdded` / `DependencyRemoved`); leaf module importing only `cane/key` and `cane/component/symbol_table`.
- `cane/component/yield`: coroutine-shaped component body — opaque `Handle`, `yield`, and `run`; the body runs in a worker process and each `yield` hands the kernel one op.
- `cane/component/schema`: user-side schema declaration layer — `new`, `in_namespace`, `required`, `optional`, `on_event`, `provides`, `operation`, `start`, `build`, `read`, `write`; delegates to `eff.schema`.
- `cane/env`: environment — component registry, lifecycle, scheduling, runtime-owned `ComponentId` allocation, and `ProviderIndex`.
- `cane/component`: component actor — lifecycle phase, effect iterator, local `SymbolTable`, undo stack, committed dependency providers, and active dependency event delivery.
- `cane/core`: core orchestrator actor; `cane/protocol`: actor messages and cross-layer results/errors; `cane/supervisor`: fixed runtime supervision.
- `cane_example/`: independent consumer package with the human-runnable multi-tenant log service example; its own README holds the module map.
- `cane`: package entry — `start` and `start_supervised` delegate to `core.start` and `supervisor.start`.
- `src/cane/runtime/`: OTP actor boundary, opaque `process` facade, and thin Erlang FFI-only facilities. Domain modules and tests import `cane/runtime/process`; `cane/runtime/ffi` stays internal to `src/cane/runtime/`.
- `test/`: lifecycle, effect, call, tree, key, symbol-table environment, provider-index, namespace, typed key helpers, and replacement tests.

## FFI and gate constraints

`scripts/check_gate.sh` enforces the static constraints:

- Author Gleam code must not import `gleam/io`, `gleam/erlang`, `gleam/time`, or `gleam/random`, and must not use `os:` FFI.
- `erlang:` and `@external(erlang, ...)` declarations are allowed only under `src/cane/runtime/`.
- No author `.gleam` file may contain the substring `atom` (case-insensitive), including comments and tests.
- Terminal output for cane itself goes through `process.println` from `src/cane/runtime/`; `cane_example` is an external consumer package and prints with `gleam/io`. OTP facilities inside cane are wrapped there rather than reimplemented.

## Link and crash semantics

- A dynamically instantiated child is linked to its parent with `process.link`. Link failure propagation is bidirectional for abnormal exits: an abnormal crash of either side propagates along the link.
- Graceful component retirement stops its actor with a normal exit, which does not propagate along links. Supervisor shutdown terminates temporary children with OTP `shutdown` (which can propagate along links) while the core and its factory supervisor are stopped together.
- On graceful retirement, the provider immediately stops being published, waits for dependents to leave, then runs its undo stack in reverse order.
- Components are monitored by the core. An unexpected crash produces a `ComponentCrashed` error and the core converges by removing the crashed component and retiring attached descendants.
- Undo state is process-local and is lost when a component crashes. Compensation for external side effects must come from an external strategy such as an owning component/provider, a supervised cleanup worker, an external TTL/lease, or startup cleanup.
