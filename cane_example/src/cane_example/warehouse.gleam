//// Warehouse provider serving stock level reads and stock reservation writes.

import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane_example/contracts.{type Contracts}
import gleam/dynamic
import gleam/int
import gleam/result

pub fn schema(rules: Contracts, initial_stock: Int) -> eff.ComponentSchema {
  cs.new("warehouse")
  |> cs.in_namespace(rules.namespace)
  |> cs.provides([rules.stock])
  |> cs.operation(
    rules.stock,
    "level",
    cs.read(fn(current: Value) {
      use level <- result.try(contracts.decode_stock(current))
      Ok(dynamic.int(level))
    }),
  )
  |> cs.operation(
    rules.stock,
    "reserve",
    cs.write(fn(arg, current) {
      use quantity <- result.try(contracts.decode_quantity(arg))
      use available <- result.try(contracts.decode_stock(current))
      case quantity > 0 && available >= quantity {
        True -> {
          let remaining = available - quantity
          Ok(#(dynamic.int(remaining), dynamic.int(remaining)))
        }
        False ->
          Error(
            "insufficient stock: requested "
            <> int.to_string(quantity)
            <> ", available "
            <> int.to_string(available),
          )
      }
    }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(rules.stock, initial_stock) })
    Nil
  })
  |> cs.build()
}
