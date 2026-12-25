//// Opaque component identity and the runtime-owned id generator.
////
//// `ComponentId` values can only be minted by a `Generator`; there is no
//// integer conversion. Use `compare` for deterministic ordering and
//// `format` for display or fingerprints only.

import gleam/int
import gleam/order.{type Order}

pub opaque type ComponentId {
  ComponentId(Int)
}

/// Monotonic id source used by the runtime. Production code allocates ids
/// through `Env`; standalone actors and tests may use an isolated generator.
pub opaque type Generator {
  Generator(next: Int)
}

pub fn new_generator() -> Generator {
  Generator(next: 1)
}

pub fn allocate(generator: Generator) -> #(ComponentId, Generator) {
  let Generator(next) = generator
  #(ComponentId(next), Generator(next: next + 1))
}

pub fn compare(left: ComponentId, right: ComponentId) -> Order {
  let ComponentId(left_value) = left
  let ComponentId(right_value) = right
  int.compare(left_value, right_value)
}

/// Human-readable label for display and fingerprints; never parse it back.
pub fn format(id: ComponentId) -> String {
  let ComponentId(value) = id
  "component-" <> int.to_string(value)
}
