//// User-side schema declaration pipeline: builds `effect.ComponentSchema` from
//// `KeySchema` contracts and a `cane/component/yield` body by delegating to `cane/effect`.

import cane/component/peer
import cane/component/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import cane/component/yield
import cane/effect as eff
import cane/key.{type Key, type KeySchema, type Namespace, default_namespace}
import gleam/list
import gleam/option.{type Option, None, Some}

pub opaque type ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    name: String,
    namespace: Namespace,
    deps: List(KeySchema),
    optional_deps: List(KeySchema),
    provides: List(KeySchema),
    operations: List(#(Key, String, OperationHandler)),
    body: Option(fn(yield.Handle) -> Nil),
    on_event: Option(fn(peer.Event) -> Nil),
  )
}

/// Starts a builder in the default namespace with no deps, provides,
/// operations, or body.
pub fn new(name: String) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    name: name,
    namespace: default_namespace(),
    deps: [],
    optional_deps: [],
    provides: [],
    operations: [],
    body: None,
    on_event: None,
  )
}

pub fn in_namespace(
  b: ComponentSchemaBuilder,
  namespace: Namespace,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, namespace: namespace)
}

/// Appends required dependency schemas to the builder.
pub fn required(
  b: ComponentSchemaBuilder,
  schemas: List(KeySchema),
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, deps: list.append(b.deps, schemas))
}

/// Appends dependency schemas that may be absent without blocking startup.
pub fn optional(
  b: ComponentSchemaBuilder,
  schemas: List(KeySchema),
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    ..b,
    optional_deps: list.append(b.optional_deps, schemas),
  )
}

pub fn provides(
  b: ComponentSchemaBuilder,
  schemas: List(KeySchema),
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, provides: schemas)
}

/// Registers `handler` for `schema`'s `op`; a later registration of the
/// same key and op replaces the earlier one.
pub fn operation(
  b: ComponentSchemaBuilder,
  schema: KeySchema,
  op: String,
  handler: OperationHandler,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    ..b,
    operations: list.append(b.operations, [#(schema.name, op, handler)]),
  )
}

/// Sets the coroutine body started on component load; a normal return means
/// `eff.Done`.
pub fn start(
  b: ComponentSchemaBuilder,
  body: fn(yield.Handle) -> Nil,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, body: Some(body))
}

/// Registers a synchronous handler for dependency handle changes.
pub fn on_event(
  b: ComponentSchemaBuilder,
  handler: fn(peer.Event) -> Nil,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, on_event: Some(handler))
}

/// Assembles the schema; when `start` was never called the body does nothing and
/// finishes with an implicit `eff.Done`.
pub fn build(b: ComponentSchemaBuilder) -> eff.ComponentSchema {
  let body = case b.body {
    Some(body) -> body
    None -> fn(_handle: yield.Handle) -> Nil { Nil }
  }
  let effect = fn() -> eff.Effect { yield.run(body) }
  let builder =
    eff.schema(b.name, effect)
    |> eff.in_namespace(b.namespace)
    |> eff.required(list.map(b.deps, fn(dep) { dep.name }))
    |> eff.optional(list.map(b.optional_deps, fn(dep) { dep.name }))
    |> eff.provides(list.map(b.provides, fn(provided) { provided.name }))
  let with_operations =
    list.fold(b.operations, builder, fn(acc, entry) {
      let #(key, op, handler) = entry
      eff.operation(acc, key, op, handler)
    })
  let with_events = case b.on_event {
    Some(handler) -> eff.on_event(with_operations, handler)
    None -> with_operations
  }
  eff.build(with_events)
}

/// Keeps the binding value unchanged and returns `respond`'s outcome; fails
/// with `Error("binding missing")` when `current` is `None`.
pub fn read(
  respond: fn(Value) -> Result(OperationOutcome, String),
) -> OperationHandler {
  fn(_arg: OperationArg, current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    case current {
      None -> Error("binding missing")
      Some(value) ->
        case respond(value) {
          Ok(outcome) -> Ok(#(value, outcome))
          Error(reason) -> Error(reason)
        }
    }
  }
}

/// Replaces the binding value with `update`'s result; fails with
/// `Error("binding missing")` when `current` is `None`.
pub fn write(
  update: fn(OperationArg, Value) -> Result(#(Value, OperationOutcome), String),
) -> OperationHandler {
  fn(arg: OperationArg, current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    case current {
      None -> Error("binding missing")
      Some(value) -> update(arg, value)
    }
  }
}
