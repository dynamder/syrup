# cane

Cane is a Gleam component runtime built on a layered lifecycle state machine and a distributed binding table.

- A component is a BEAM process with its own lifecycle phase (`Inactive`, `Loading`, `Active`, `Unloading`), effect iterator, own bindings, dependency-provider view, and undo stack.
- The core actor owns global scheduling (`Stable` / `Unstable`), the component registry, provider claims, dependency resolution, and monitors. It never stores key values.
- Binding values exist only in the provider component that provides them; other components resolve providers through their view and call into the provider mailbox directly.

## Key API

- `cane.start()` / `cane.start_supervised()` start the runtime core.
- `core.insert(core, parent, schema)` adds a component and settles to a stable state.
- `core.retire(core, id)` marks a component and its descendants retired, then settles.
- `core.replace(core, old_id, schema)` retires the old provider to quiescence and inserts the replacement to quiescence. The replacement keeps the old component's parent pointer; if that parent disappeared, replace fails with the parent error instead of inserting the replacement as a root.
- `core.settle(core)` drives the environment until stable and returns accumulated errors.
- `core.lookup(core, caller, key)` resolves `key` within the caller component's schema namespace and reads the published provider value.
- `cane/binding` defines `Key`, `Value`, `Namespace`, `default_namespace`, and `KeySchema(namespace, name, ops)` built with `binding.key_schema(namespace, name, ops)`.
- `eff.schema(...)` builds a `ComponentSchema` in `binding.default_namespace`; `eff.schema_in(namespace, ...)` selects an explicit namespace; `eff.schema_for(key_schema, ...)` builds a typed provider schema in the key schema's namespace.
- `eff.EffectAction` has `Provide`, `Call`, `Instantiate`, and `RunCustom`. `eff.EffectFeedback` carries `Nothing`, `Value`, `Component`, and `Custom`; `eff.Undo` records `RemoveOwnBinding`, `RestoreProviderValue`, `RetireChild`, and `CustomUndo` on a LIFO stack.
- `eff.provide` and `eff.decode_outcome` are the typed key helpers.

### Minimal example

```gleam
import cane/binding
import cane/core
import cane/effect as eff
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{None, Some}

fn done() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Done, done())
  })
}

fn decode_string(value: Dynamic) -> Result(String, String) {
  case decode.run(value, decode.string) {
    Ok(text) -> Ok(text)
    Error(_) -> Error("expected string")
  }
}

pub fn main() -> Nil {
  let assert Ok(runtime) = core.start()
  let greeting =
    binding.key_schema(binding.default_namespace, "greeting", ["get"])

  let provider =
    eff.schema_for(greeting, "greeter", [], fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Next(eff.provide(greeting, "hello")), done())
      })
    })

  let assert Ok(inserted) = core.insert(runtime, None, provider)
  assert inserted.errors == []
  let assert Ok(found) = core.lookup(runtime, inserted.value, greeting.name)
  let assert Some(value) = found.value
  let assert Ok("hello") = decode_string(value)
  Nil
}
```

## Namespace

Every `ComponentSchema` carries a `Namespace`. Registry providers, claims, dependency resolution, target views, lookup, and publication checks are partitioned by `(Namespace, Key)`.

- `eff.schema` defaults to `binding.default_namespace`; existing default-namespace usage stays unchanged. Use `eff.schema_in` for explicit scopes, or `eff.schema_for` for typed providers.
- Components resolve their `deps`, `provides`, and `Call` keys within their own schema namespace.
- `core.lookup(core, caller, key)` resolves within the caller's namespace.
- The same key can be `Active` simultaneously in different namespaces without colliding or cross-resolving. Claims remain exclusive per `(Namespace, Key)`: a conflicting provider in the same namespace waits `Inactive` until the current provider leaves.
- Instantiated children use their own schema namespace; the parent pointer remains id-based.

## Typed key helpers

`cane/binding` defines `KeySchema(namespace, name, ops)`, constructed with `binding.key_schema(namespace, name, ops)`:

- `eff.schema_for(key_schema, name, deps, effect)` builds a typed provider schema in the key schema's namespace that provides the key schema's name. Prefer it for typed providers.
- `eff.provide(key_schema, value)` encodes a typed value as `Provide(key, value)`. The action carries only the key and publishes in the component schema's namespace, so typed providers must be built with `eff.schema_for` (or manually align `eff.schema_in` with the key schema namespace); otherwise the binding lands in the wrong namespace.
- Decoding a stored `Value` simply calls the user's decoder.
- `eff.decode_outcome(decoder, feedback)` decodes only `EffectFeedback::Value`; `EffectFeedback::Custom`, `EffectFeedback::Component`, and `EffectFeedback::Nothing` are errors, so side-effect results are never mistaken for key values.

The kernel does not interpret key semantics. Each operation is registered separately with `eff.with_operation(schema, key, op, handler)`. An `OperationHandler` is `fn(Dynamic, Option(Value)) -> Result(#(Value, Dynamic), String)`: it receives the operation argument and current binding snapshot and returns the new value and outcome, decoded with the same decoder. `eff.Call(key, op, arg)` selects the handler by key then op; missing keys, bindings, or handlers surface explicit call errors.

## Replacement and dependent reactivation

`core.replace(core, old_id, schema)` is the production replacement flow: retire the old provider and settle, then insert the replacement and settle. Dependents of the old provider unload during the retirement settle, then reactivate after the new provider becomes `Active` and re-run their effects against the new value.

## Custom actions and failure semantics

- `Custom = fn() -> Dynamic` runs in a separate OTP worker process; its return value comes back as `EffectFeedback::Custom(Dynamic)` and is never treated as a key value. A closure can call `eff.register_undo(fn() -> Nil)` to append compensations to the component undo stack (LIFO); registered compensations are preserved even if the closure raises.
- Foreign `Call` actions wait up to 1 second (`call_timeout_ms`). A provider DOWN or timeout becomes an explicit error instead of a hung call. On timeout the caller reports the provider unresponsive, the core terminates it through the OTP monitor/DOWN crash path, the provider table (including any late write) is discarded, and dependents unload.
- Core queries (`CheckView`, provider-handle lookup) use safe calls; a core failure surfaces `CoreUnavailable` and unloads the caller rather than crashing the component actor.

## Demo

Run from the `cane/` directory:

```sh
gleam run --module cane/demo
```

The demo uses the real OTP runtime and prints deterministic, labeled sections for the typed key helpers, provider plus dependent `Call`, dynamic `Instantiate` child, namespace isolation, and replacement with dependent reactivation. It exits with status `0` after printing `=== demo complete ===`.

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

Project layout:

- `src/cane.gleam` and `src/cane/*.gleam`: public runtime, binding primitives, effect protocol, environment, typed key helpers, undo registration, and supervisor.
- `src/cane/runtime/`: OTP actor boundary, opaque `process` facade, and thin Erlang FFI-only facilities. Domain modules and tests import `cane/runtime/process`; `cane/runtime/ffi` stays internal to `src/cane/runtime/`.
- `test/`: lifecycle, effect, call, tree, namespace, typed key helpers, and replacement tests.

## FFI and gate constraints

`scripts/check_gate.sh` enforces the static constraints:

- Author Gleam code must not import `gleam/io`, `gleam/erlang`, `gleam/time`, or `gleam/random`, and must not use `os:` FFI.
- `erlang:` and `@external(erlang, ...)` declarations are allowed only under `src/cane/runtime/`.
- No author `.gleam` file may contain the substring `atom` (case-insensitive), including comments, demo code, and tests.
- Terminal output for the demo goes through `process.println` from `src/cane/runtime/`; OTP facilities are wrapped there rather than reimplemented.

## Link and crash semantics

- A dynamically instantiated child is linked to its parent with `process.link`. Link failure propagation is bidirectional for abnormal exits: an abnormal crash of either side propagates along the link.
- Graceful component retirement stops its actor with a normal exit, which does not propagate along links. Supervisor shutdown terminates temporary children with OTP `shutdown` (which can propagate along links) while the core and its factory supervisor are stopped together.
- On graceful retirement, the provider immediately stops being published, waits for dependents to leave, then runs its undo stack in reverse order.
- Components are monitored by the core. An unexpected crash produces a `ComponentCrashed` error and the core converges by removing the crashed component and retiring attached descendants.
- Undo state is process-local and is lost when a component crashes. Compensation for external side effects must come from an external strategy such as an owning component/provider, a supervised cleanup worker, an external TTL/lease, or startup cleanup.
