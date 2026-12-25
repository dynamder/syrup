//// User-side schema declaration pipeline: builds `effect.ComponentSchema` from
//// `KeySchema` contracts and a `flow.AstNode` program by delegating to `cane/effect`.

import cane/effect as eff
import cane/flow
import cane/key.{type Key, type KeySchema, type Namespace, default_namespace}
import cane/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import gleam/list
import gleam/option.{type Option, None, Some}

pub opaque type ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    name: String,
    namespace: Namespace,
    deps: List(KeySchema),
    provides: List(KeySchema),
    operations: List(#(Key, String, OperationHandler)),
    node: Option(flow.AstNode),
  )
}

/// Starts a builder in the default namespace with no deps, provides,
/// operations, or start node.
pub fn new(name: String) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(
    name: name,
    namespace: default_namespace(),
    deps: [],
    provides: [],
    operations: [],
    node: None,
  )
}

pub fn in_namespace(
  b: ComponentSchemaBuilder,
  namespace: Namespace,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, namespace: namespace)
}

pub fn requires(
  b: ComponentSchemaBuilder,
  schemas: List(KeySchema),
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, deps: schemas)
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

pub fn start(
  b: ComponentSchemaBuilder,
  node: flow.AstNode,
) -> ComponentSchemaBuilder {
  ComponentSchemaBuilder(..b, node: Some(node))
}

/// Assembles the schema; when `start` was never called the component body runs
/// `flow.Op(eff.Done)` and finishes immediately.
pub fn build(b: ComponentSchemaBuilder) -> eff.ComponentSchema {
  let effect = fn() -> eff.Effect {
    case b.node {
      Some(node) -> flow.run(node)
      None -> flow.run(flow.Op(eff.Done))
    }
  }
  let builder =
    eff.schema(b.name, effect)
    |> eff.in_namespace(b.namespace)
    |> eff.requires(list.map(b.deps, fn(dep) { dep.name }))
    |> eff.provides(list.map(b.provides, fn(provided) { provided.name }))
  let with_operations =
    list.fold(b.operations, builder, fn(acc, entry) {
      let #(key, op, handler) = entry
      eff.operation(acc, key, op, handler)
    })
  eff.build(with_operations)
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
