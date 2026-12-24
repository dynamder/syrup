//// Reversible effects recorded on a component undo stack.

import cane/types.{type ComponentId, type Key, type Value}
import gleam/option.{type Option}

pub type Undo {
  RemoveOwnBinding(component: ComponentId, key: Key)
  RestoreProviderValue(provider: ComponentId, key: Key, previous: Option(Value))
  RetireChild(root: ComponentId)
  Custom(run: fn() -> Nil)
}
