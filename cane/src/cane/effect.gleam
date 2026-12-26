//// Effect protocol, feedback, undo, schemas, and typed key helpers.

import cane/component/id.{type ComponentId}
import cane/component/peer
import cane/component/symbol_table.{
  type OperationArg, type OperationHandler, type Value,
}
import cane/key.{type Key, type KeySchema, type Namespace, default_namespace}
import cane/runtime/process
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Custom =
  fn() -> Dynamic

pub type EffectFeedback {
  Nothing
  Value(value: Value)
  Component(component: ComponentId)
  Custom(value: Dynamic)
  Unavailable(reason: String)
}

pub type Undo {
  RemoveOwnBinding(component: ComponentId, key: Key)
  RestoreProviderValue(provider: ComponentId, key: Key, previous: Option(Value))
  RetireChild(root: ComponentId)
  CustomUndo(run: fn() -> Nil)
}

pub type Effect {
  Effect(next: fn(EffectFeedback) -> #(EffectOp, Effect))
}

pub type EffectOp {
  Provide(key: Key, value: Value)
  Call(key: Key, op: String, arg: OperationArg)
  Instantiate(schema: ComponentSchema)
  RunCustom(run: Custom)
  Done
  Abort
}

pub type Dependency {
  Required(key: Key)
  Optional(key: Key)
}

pub type ComponentSchema {
  ComponentSchema(
    namespace: Namespace,
    name: String,
    deps: List(Dependency),
    provides: List(Key),
    effect: fn() -> Effect,
    operations: Dict(Key, Dict(String, OperationHandler)),
    on_event: Option(fn(peer.Event) -> Nil),
  )
}

/// Fluent builder for `ComponentSchema`. Defaults to the default namespace
/// with no deps, provides, or operations.
pub opaque type SchemaBuilder {
  SchemaBuilder(schema: ComponentSchema)
}

pub fn schema(name: String, effect: fn() -> Effect) -> SchemaBuilder {
  SchemaBuilder(ComponentSchema(
    namespace: default_namespace(),
    name: name,
    deps: [],
    provides: [],
    effect: effect,
    operations: dict.new(),
    on_event: None,
  ))
}

pub fn in_namespace(
  builder: SchemaBuilder,
  namespace: Namespace,
) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  SchemaBuilder(ComponentSchema(..schema, namespace: namespace))
}

/// Appends dependency keys that must resolve before startup.
pub fn required(builder: SchemaBuilder, keys: List(Key)) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  let added = list.map(keys, fn(key: Key) { Required(key) })
  SchemaBuilder(
    ComponentSchema(..schema, deps: list.append(schema.deps, added)),
  )
}

/// Appends dependency keys that may be absent without blocking startup.
pub fn optional(builder: SchemaBuilder, keys: List(Key)) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  let added = list.map(keys, fn(key: Key) { Optional(key) })
  SchemaBuilder(
    ComponentSchema(..schema, deps: list.append(schema.deps, added)),
  )
}

pub fn provides(builder: SchemaBuilder, keys: List(Key)) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  SchemaBuilder(ComponentSchema(..schema, provides: keys))
}

/// Registers `handler` for `key`'s `op`; each operation has its own handler.
pub fn operation(
  builder: SchemaBuilder,
  key: Key,
  op: String,
  handler: OperationHandler,
) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  let key_operations = case dict.get(schema.operations, key) {
    Ok(operations) -> dict.insert(operations, op, handler)
    Error(_) -> dict.insert(dict.new(), op, handler)
  }
  SchemaBuilder(
    ComponentSchema(
      ..schema,
      operations: dict.insert(schema.operations, key, key_operations),
    ),
  )
}

/// Registers a synchronous handler for dependency handle changes; it runs in
/// the component actor, so it must not block on itself.
pub fn on_event(
  builder: SchemaBuilder,
  handler: fn(peer.Event) -> Nil,
) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  SchemaBuilder(ComponentSchema(..schema, on_event: Some(handler)))
}

pub fn build(builder: SchemaBuilder) -> ComponentSchema {
  let SchemaBuilder(schema) = builder
  schema
}

pub fn required_keys(deps: List(Dependency)) -> List(Key) {
  list.filter_map(deps, fn(dep: Dependency) -> Result(Key, Nil) {
    case dep {
      Required(key) -> Ok(key)
      Optional(_) -> Error(Nil)
    }
  })
}

pub fn optional_keys(deps: List(Dependency)) -> List(Key) {
  list.filter_map(deps, fn(dep: Dependency) -> Result(Key, Nil) {
    case dep {
      Required(_) -> Error(Nil)
      Optional(key) -> Ok(key)
    }
  })
}

pub fn advance(
  effect: Effect,
  feedback: EffectFeedback,
) -> #(EffectOp, Effect) {
  case effect {
    Effect(next) -> next(feedback)
  }
}

/// Encodes `value` as a Provide op for `key_schema.name`.
pub fn provide(key_schema: KeySchema, value: a) -> EffectOp {
  Provide(key_schema.name, process.to_dynamic(value))
}

/// Decodes only `Value`; `Unavailable` surfaces its reason, other feedback
/// kinds report a mismatch.
pub fn decode_outcome(
  decoder: fn(Value) -> Result(a, String),
  feedback: EffectFeedback,
) -> Result(a, String) {
  case feedback {
    Value(value) -> decoder(value)
    Custom(_) -> Error("custom feedback is not a key value")
    Component(_) -> Error("component feedback is not a key value")
    Unavailable(reason) -> Error(reason)
    Nothing -> Error("missing effect feedback")
  }
}

/// Registers a compensating action inside a Custom closure's worker process.
pub fn register_undo(run: fn() -> Nil) -> Nil {
  process.register_undo(run)
}
