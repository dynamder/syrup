//// Tenant wiring: contracts, providers, and a checkout order component.

import cane/component/id.{type ComponentId}
import cane_example/checkout
import cane_example/contracts
import cane_example/pricing
import cane_example/runtime
import cane_example/trace
import cane_example/warehouse
import gleam/option.{type Option, None, Some}

pub type Tenant {
  Tenant(
    contracts: contracts.Contracts,
    stock_id: ComponentId,
    price_id: Option(ComponentId),
    checkout_id: ComponentId,
  )
}

pub fn wire(
  rt: runtime.Runtime,
  name: String,
  initial_stock: Int,
  pricing_plan: Option(pricing.Pricing),
  order: checkout.Order,
  channels: trace.Channels,
) -> Tenant {
  let rules = contracts.for_tenant(name)
  let stock_id = runtime.insert(rt, warehouse.schema(rules, initial_stock))
  let price_id = case pricing_plan {
    Some(plan) -> Some(runtime.insert(rt, pricing.schema(rules, plan)))
    None -> None
  }
  let checkout_id =
    runtime.insert(rt, checkout.schema(rules, name, order, channels))
  Tenant(
    contracts: rules,
    stock_id: stock_id,
    price_id: price_id,
    checkout_id: checkout_id,
  )
}
