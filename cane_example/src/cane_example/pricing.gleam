//// Pricing provider serving unit price quotes, with a degraded variant whose
//// handler always fails.

import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane_example/contracts.{type Contracts}
import gleam/dynamic
import gleam/result

pub type Pricing {
  Quoted(unit_price: Int)
  Degraded
}

pub fn schema(rules: Contracts, pricing: Pricing) -> eff.ComponentSchema {
  let #(name, initial, quote) = case pricing {
    Quoted(unit_price) -> #(
      "pricing",
      unit_price,
      cs.read(fn(current: Value) {
        use price <- result.try(contracts.decode_price(current))
        Ok(dynamic.int(price))
      }),
    )
    Degraded -> #(
      "pricing-degraded",
      0,
      cs.read(fn(_current: Value) { Error("pricing unavailable") }),
    )
  }
  cs.new(name)
  |> cs.in_namespace(rules.namespace)
  |> cs.provides([rules.price])
  |> cs.operation(rules.price, "quote", quote)
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(rules.price, initial) })
    Nil
  })
  |> cs.build()
}
