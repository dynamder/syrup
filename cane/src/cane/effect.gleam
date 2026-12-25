//// Effect protocol and component declarations.

import cane/step_result.{type StepResult}
import cane/types.{
  type Key, type Namespace, type OperationHandler, type Value, default_namespace,
}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}

pub type Custom =
  fn() -> Dynamic

pub type Effect {
  Effect(next: fn(StepResult) -> #(EffectStep, Effect))
}

pub type EffectFactory =
  fn() -> Effect

pub type EffectStep {
  Next(step: Step)
  Done
  Abort
}

pub type Step {
  Provide(key: Key, value: Value)
  Operate(key: Key, op: String, arg: Dynamic)
  Instantiate(schema: ComponentSchema)
  Custom(run: Custom)
}

pub type ComponentSchema {
  ComponentSchema(
    namespace: Namespace,
    name: String,
    deps: List(Key),
    provides: List(Key),
    effect: EffectFactory,
    operations: Dict(Key, Dict(String, OperationHandler)),
  )
}

pub fn schema(
  name: String,
  deps: List(Key),
  provides: List(Key),
  effect: EffectFactory,
) -> ComponentSchema {
  ComponentSchema(
    namespace: default_namespace,
    name:,
    deps:,
    provides:,
    effect:,
    operations: dict.new(),
  )
}

/// Builds a schema whose deps, provides, and operations resolve only within
/// `namespace`.
pub fn schema_in(
  namespace: Namespace,
  name: String,
  deps: List(Key),
  provides: List(Key),
  effect: EffectFactory,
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

pub fn step(effect: Effect, last: StepResult) -> #(EffectStep, Effect) {
  case effect {
    Effect(next) -> next(last)
  }
}
