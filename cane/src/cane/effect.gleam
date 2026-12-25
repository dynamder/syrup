//// Effect protocol, feedback, undo, schemas, and typed key helpers.

import cane/runtime/process
import cane/symbol_table.{
  type Key, type KeySchema, type Namespace, type Value, default_namespace,
}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}

pub opaque type ComponentId {
  ComponentId(Int)
}

pub fn initial_component_id() -> ComponentId {
  ComponentId(1)
}

pub fn component_id_from_int(value: Int) -> Result(ComponentId, String) {
  case value > 0 {
    True -> Ok(ComponentId(value))
    False -> Error("component id must be positive")
  }
}

pub fn component_id_to_int(id: ComponentId) -> Int {
  let ComponentId(value) = id
  value
}

pub fn component_id_successor(id: ComponentId) -> ComponentId {
  let ComponentId(value) = id
  ComponentId(value + 1)
}

pub type Custom =
  fn() -> Dynamic

pub type EffectFeedback {
  Nothing
  Value(value: Value)
  Component(component: ComponentId)
  Custom(value: Dynamic)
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
  Next(action: EffectAction)
  Done
  Abort
}

pub type EffectAction {
  Provide(key: Key, value: Value)
  Call(key: Key, op: String, arg: Dynamic)
  Instantiate(schema: ComponentSchema)
  RunCustom(run: Custom)
}

pub type ComponentSchema {
  ComponentSchema(
    namespace: Namespace,
    name: String,
    deps: List(Key),
    provides: List(Key),
    effect: fn() -> Effect,
    operations: Dict(Key, Dict(String, OperationHandler)),
  )
}

pub type OperationHandler =
  fn(Dynamic, Option(Value)) -> Result(#(Value, Dynamic), String)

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
  ))
}

pub fn in_namespace(
  builder: SchemaBuilder,
  namespace: Namespace,
) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  SchemaBuilder(ComponentSchema(..schema, namespace: namespace))
}

pub fn requires(builder: SchemaBuilder, deps: List(Key)) -> SchemaBuilder {
  let SchemaBuilder(schema) = builder
  SchemaBuilder(ComponentSchema(..schema, deps: deps))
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

pub fn build(builder: SchemaBuilder) -> ComponentSchema {
  let SchemaBuilder(schema) = builder
  schema
}

pub fn advance(
  effect: Effect,
  feedback: EffectFeedback,
) -> #(EffectOp, Effect) {
  case effect {
    Effect(next) -> next(feedback)
  }
}

/// Encodes `value` as a Provide action for `key_schema.name`.
pub fn provide(key_schema: KeySchema, value: a) -> EffectAction {
  Provide(key_schema.name, process.to_dynamic(value))
}

/// Decodes only `EffectFeedback::Value`; other feedback kinds are errors.
pub fn decode_outcome(
  decoder: fn(Value) -> Result(a, String),
  feedback: EffectFeedback,
) -> Result(a, String) {
  case feedback {
    Value(value) -> decoder(value)
    Custom(_) -> Error("custom feedback is not a key value")
    Component(_) -> Error("component feedback is not a key value")
    Nothing -> Error("missing effect feedback")
  }
}

/// Registers a compensating action inside a Custom closure's worker process.
pub fn register_undo(run: fn() -> Nil) -> Nil {
  process.register_undo(run)
}
