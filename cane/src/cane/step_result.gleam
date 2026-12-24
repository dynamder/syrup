//// Values fed back into an effect after each step.

import cane/types.{type ComponentId, type Value}
import gleam/dynamic.{type Dynamic}

pub type StepResult {
  Nothing
  Value(value: Value)
  Component(component: ComponentId)
  Custom(value: Dynamic)
}
