//// Shipment child component providing shipment status and tracking.

import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane_example/contracts.{type Contracts}
import gleam/dynamic
import gleam/result

pub fn schema(rules: Contracts, order_id: String) -> eff.ComponentSchema {
  let shipment_key = contracts.shipment_for(rules, order_id)
  cs.new("shipment-" <> order_id)
  |> cs.in_namespace(rules.namespace)
  |> cs.provides([shipment_key])
  |> cs.operation(
    shipment_key,
    "track",
    cs.read(fn(current: Value) {
      use status <- result.try(contracts.decode_shipment(current))
      Ok(dynamic.string(status))
    }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ =
      yield(handle, fn() {
        eff.provide(shipment_key, "dispatched:" <> order_id)
      })
    Nil
  })
  |> cs.build()
}
