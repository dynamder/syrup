//// Effect protocol and component declarations.

import cane/step_result.{type StepResult}
import cane/types.{
  type Key, type Namespace, type OperationHandler, type Value, default_namespace,
}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}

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
    operation: Option(OperationHandler),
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
    operation: None,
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
  ComponentSchema(namespace:, name:, deps:, provides:, effect:, operation: None)
}

/// Places an existing schema in `namespace`; its keys are resolved there.
pub fn with_namespace(
  schema: ComponentSchema,
  namespace: Namespace,
) -> ComponentSchema {
  ComponentSchema(..schema, namespace: namespace)
}

pub fn with_operation(
  schema: ComponentSchema,
  operation: OperationHandler,
) -> ComponentSchema {
  ComponentSchema(..schema, operation: Some(operation))
}

pub fn step(effect: Effect, last: StepResult) -> #(EffectStep, Effect) {
  case effect {
    Effect(next) -> next(last)
  }
}
