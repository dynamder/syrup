# cane

Cane is a Gleam component runtime built on a layered lifecycle state machine and a distributed binding table.

- A component is a BEAM process with its own lifecycle phase (`Inactive`, `Loading`, `Active`, `Unloading`), effect iterator, own bindings, dependency-provider view, and undo stack.
- The core actor owns global scheduling (`Stable` / `Unstable`), the component registry, provider claims, dependency resolution, and monitors. It never stores key values.
- Binding values exist only in the provider component that provides them; other components resolve providers through their view and operate on the provider mailbox directly.

## Key API

- `cane.start()` / `cane.start_supervised()` start the runtime core.
- `core.insert(core, parent, schema)` adds a component and settles to a stable state.
- `core.retire(core, id)` marks a component and its descendants retired, then settles.
- `core.replace(core, old_id, schema)` retires the old provider to quiescence and inserts the replacement to quiescence. The replacement keeps the old component's parent pointer; if that parent disappeared, replace fails with the parent error instead of inserting the replacement as a root.
- `core.settle(core)` drives the environment until stable and returns accumulated errors.
- `core.lookup(core, caller, key)` resolves `key` within the caller component's schema namespace and reads the published provider value.
- `eff.schema(...)` builds a `ComponentSchema` in `types.default_namespace`; `eff.schema_in(namespace, ...)` selects an explicit namespace.
- `eff.Step` has `Provide`, `Operate`, `Instantiate`, and `Custom`. `Undo` records `RemoveOwnBinding`, `RestoreProviderValue`, `RetireChild`, and `Custom` on a LIFO stack.
- `cane/key` provides typed key contracts.

### Minimal example

```gleam
import cane/core
import cane/effect as eff
import cane/key
import cane/step_result as sr
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{None, Some}

fn done() -> eff.Effect {
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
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
  let greeting = key.default_contract("greeting", ["get"], decode_string)

  let provider =
    key.schema(greeting, "greeter", [], fn() -> eff.Effect {
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(key.provide(greeting, "hello")), done())
      })
    })

  let assert Ok(inserted) = core.insert(runtime, None, provider)
  assert inserted.errors == []
  let assert Ok(found) =
    core.lookup(runtime, inserted.value, key.key_of(greeting))
  let assert Some(value) = found.value
  let assert Ok("hello") = key.decode(greeting, value)
  Nil
}
```

## Namespace

Every `ComponentSchema` carries a `Namespace`. Registry providers, claims, dependency resolution, target views, lookup, and publication checks are partitioned by `(Namespace, Key)`.

- `eff.schema` defaults to `types.default_namespace`; existing default-namespace usage stays unchanged. Use `eff.schema_in` for explicit scopes, or `key.schema` for typed providers.
- Components resolve their `deps`, `provides`, and `Operate` keys within their own schema namespace.
- `core.lookup(core, caller, key)` resolves within the caller's namespace.
- The same key can be `Active` simultaneously in different namespaces without colliding or cross-resolving. Claims remain exclusive per `(Namespace, Key)`: a conflicting provider in the same namespace waits `Inactive` until the current provider leaves.
- Instantiated children use their own schema namespace; the parent pointer remains id-based.

## Typed key contract

`cane/key` wraps a `Namespace`, `Key`, `KeySchema`, and decoder in `KeyContract(a)`:

- `key.contract(namespace, key, ops, decode)` and `key.default_contract(key, ops, decode)` build contracts.
- `key.key_of`, `key.namespace_of`, and `key.schema_of` expose the contract's parts.
- `key.schema(contract, name, deps, effect)` builds a typed provider schema in the contract's namespace that provides the contract's key. Prefer it for typed providers.
- `key.provide(contract, value)` encodes a typed value as `Provide(key, value)`. The step carries only the key and publishes in the component schema's namespace, so typed providers must be built with `key.schema` (or manually align `eff.schema_in` with the contract namespace); otherwise the binding lands in the wrong namespace.
- `key.decode(contract, value)` decodes a stored `Value`.
- `key.decode_outcome(contract, result)` decodes only `StepResult::Value`; `StepResult::Custom`, `StepResult::Component`, and `StepResult::Nothing` are errors, so side-effect results are never mistaken for key values.

The kernel does not interpret key semantics. Each operation is registered separately with `eff.with_operation(schema, key, op, handler)`. An `OperationHandler` is `fn(Dynamic, Option(Value)) -> Result(#(Value, Dynamic), String)`: it receives the operation argument and current binding snapshot and returns the new value and outcome, decoding them with the same key contract. `eff.Operate(key, op, arg)` selects the handler by key then op; missing keys, bindings, or handlers surface explicit operate errors.

## Replacement and dependent reactivation

`core.replace(core, old_id, schema)` is the production replacement flow: retire the old provider and settle, then insert the replacement and settle. Dependents of the old provider unload during the retirement settle, then reactivate after the new provider becomes `Active` and re-run their effects against the new value.

## Custom steps and failure semantics

- `Custom = fn() -> Dynamic` runs in a separate OTP worker process; its return value comes back as `StepResult::Custom(Dynamic)` and is never treated as a key value. A closure can call `custom.register_undo(fn() -> Nil)` to append compensations to the component undo stack (LIFO); registered compensations are preserved even if the closure raises.
- Foreign `Operate` calls wait up to 1 second (`operate_timeout_ms`). A provider DOWN or timeout becomes an explicit error instead of a hung call. On timeout the caller reports the provider unresponsive, the core terminates it through the OTP monitor/DOWN crash path, the provider table (including any late write) is discarded, and dependents unload.
- Core queries (`CheckView`, provider-handle lookup) use safe calls; a core failure surfaces `CoreUnavailable` and unloads the caller rather than crashing the component actor.

## Demo

Run from the `cane/` directory:

```sh
gleam run --module cane/demo
```

The demo uses the real OTP runtime and prints deterministic, labeled sections for the typed key contract, provider plus dependent `Operate`, dynamic `Instantiate` child, namespace isolation, and replacement with dependent reactivation. It exits with status `0` after printing `=== demo complete ===`.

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

- `src/cane.gleam` and `src/cane/*.gleam`: public runtime, effect protocol, environment, typed key contracts, custom undo service, and supervisor.
- `src/cane/runtime/`: OTP actor boundary, opaque `process` facade, and thin Erlang FFI-only facilities. Domain modules and tests import `cane/runtime/process`; `cane/runtime/ffi` stays internal to `src/cane/runtime/`.
- `test/`: lifecycle, effect, operate, tree, namespace, typed contract, and replacement tests.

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
