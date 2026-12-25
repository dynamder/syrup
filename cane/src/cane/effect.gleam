//// Effect protocol, feedback, undo, schemas, and typed key helpers.

import cane/binding.{
  type Key, type KeySchema, type Namespace, type Value, default_namespace,
}
import cane/runtime/process
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}

pub type ComponentId =
  Int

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

pub fn schema(
  name: String,
  deps: List(Key),
  provides: List(Key),
  effect: fn() -> Effect,
) -> ComponentSchema {
  schema_in(default_namespace, name, deps, provides, effect)
}

/// Builds a schema whose deps, provides, and operations resolve only within
/// `namespace`.
pub fn schema_in(
  namespace: Namespace,
  name: String,
  deps: List(Key),
  provides: List(Key),
  effect: fn() -> Effect,
) -> ComponentSchema {
  ComponentSchema(
    namespace:,
    name:,
    deps:,
    provides:,
    effect:,
    operations: dict.new(),
  )
}

/// Builds a schema in `key_schema.namespace` providing `key_schema.name`.
pub fn schema_for(
  key_schema: KeySchema,
  name: String,
  deps: List(Key),
  effect: fn() -> Effect,
) -> ComponentSchema {
  schema_in(key_schema.namespace, name, deps, [key_schema.name], effect)
}

/// Registers `handler` for `key`'s `op`; each operation has its own handler.
pub fn with_operation(
  schema: ComponentSchema,
  key: Key,
  op: String,
  handler: OperationHandler,
) -> ComponentSchema {
  let key_operations = case dict.get(schema.operations, key) {
    Ok(operations) -> dict.insert(operations, op, handler)
    Error(_) -> dict.insert(dict.new(), op, handler)
  }
  ComponentSchema(
    ..schema,
    operations: dict.insert(schema.operations, key, key_operations),
  )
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
