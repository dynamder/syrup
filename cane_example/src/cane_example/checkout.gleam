//// Checkout component: charges payment, reserves stock, quotes an optional
//// price with a fallback, spawns a shipment child, and publishes a receipt.

import cane/component/id
import cane/component/peer
import cane/component/schema as cs
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane/runtime/process as cane_process
import cane_example/contracts.{type Contracts}
import cane_example/payments
import cane_example/shipment
import cane_example/trace
import gleam/dynamic
import gleam/int
import gleam/option.{None, Some}

pub type Order {
  Order(id: String, quantity: Int)
}

const fallback_unit_price = 300

pub fn schema(
  rules: Contracts,
  tenant: String,
  order: Order,
  channels: trace.Channels,
) -> eff.ComponentSchema {
  cs.new("checkout-" <> order.id)
  |> cs.in_namespace(rules.namespace)
  |> cs.required([rules.stock])
  |> cs.optional([rules.price, contracts.shipment_for(rules, order.id)])
  |> cs.provides([contracts.receipt_for(rules, order.id)])
  |> cs.on_event(fn(event: peer.Event) -> Nil {
    handle_event(event, rules, tenant, order, channels)
  })
  |> cs.start(fn(handle: Handle) -> Nil {
    run(handle, rules, tenant, order, channels)
  })
  |> cs.build()
}

fn run(
  handle: Handle,
  rules: Contracts,
  tenant: String,
  order: Order,
  channels: trace.Channels,
) -> Nil {
  let trace.Channels(ledger, progress, _) = channels
  let charged =
    yield(handle, fn() {
      payments.charge(tenant, order.id, order.quantity, ledger)
    })
  let payment_ref = case contracts.decode_payment_reference(charged) {
    Ok(reference) -> reference
    Error(_) -> abort(handle)
  }

  let reserved =
    yield(handle, fn() {
      eff.Call(rules.stock.name, "reserve", dynamic.int(order.quantity))
    })
  let stock_left = case eff.decode_outcome(contracts.decode_stock, reserved) {
    Ok(remaining) -> {
      cane_process.send(
        progress,
        trace.StockReserved(tenant, order.id, order.quantity, remaining),
      )
      remaining
    }
    Error(_) -> abort(handle)
  }

  let quoted =
    yield(handle, fn() {
      eff.Call(rules.price.name, "quote", dynamic.int(order.quantity))
    })
  let unit_price = case quoted {
    eff.Unavailable(reason) -> {
      cane_process.send(
        progress,
        trace.PriceApplied(
          tenant,
          order.id,
          fallback_unit_price,
          "fallback",
          Some(reason),
        ),
      )
      fallback_unit_price
    }
    _ ->
      case eff.decode_outcome(contracts.decode_price, quoted) {
        Ok(price) -> {
          cane_process.send(
            progress,
            trace.PriceApplied(tenant, order.id, price, "quote", None),
          )
          price
        }
        Error(reason) -> {
          cane_process.send(
            progress,
            trace.PriceApplied(
              tenant,
              order.id,
              fallback_unit_price,
              "fallback",
              Some(reason),
            ),
          )
          fallback_unit_price
        }
      }
  }

  let spawned =
    yield(handle, fn() { eff.Instantiate(shipment.schema(rules, order.id)) })
  let shipment_child = case spawned {
    eff.Component(child) -> {
      let label = id.format(child)
      cane_process.send(
        progress,
        trace.ShipmentSpawned(tenant, order.id, label),
      )
      label
    }
    _ -> abort(handle)
  }

  let total = unit_price * order.quantity
  let receipt =
    "order="
    <> order.id
    <> " qty="
    <> int.to_string(order.quantity)
    <> " unit="
    <> int.to_string(unit_price)
    <> " total="
    <> int.to_string(total)
    <> " ref="
    <> payment_ref
    <> " stock-left="
    <> int.to_string(stock_left)
    <> " ship="
    <> shipment_child
  let _ =
    yield(handle, fn() {
      eff.provide(contracts.receipt_for(rules, order.id), receipt)
    })
  Nil
}

fn abort(handle: Handle) -> a {
  let _ = yield(handle, fn() { eff.Abort })
  panic as { "terminal yield returned" }
}

fn handle_event(
  event: peer.Event,
  rules: Contracts,
  tenant: String,
  order: Order,
  channels: trace.Channels,
) -> Nil {
  let trace.Channels(_, _, events) = channels
  case event {
    peer.DependencyAdded(key, provider) -> {
      let #(op, result) = case
        contracts.probe(rules, order.id, order.quantity, key)
      {
        Ok(probe) -> #(probe.op, refresh(provider, key, probe))
        Error(reason) -> #("unknown", Error(reason))
      }
      cane_process.send(
        events,
        trace.DependencyAdded(tenant, order.id, key, op, result),
      )
    }
    peer.DependencyRemoved(key) ->
      cane_process.send(events, trace.DependencyRemoved(tenant, order.id, key))
  }
}

fn refresh(
  provider: peer.Peer,
  key: String,
  probe: contracts.Probe,
) -> Result(String, String) {
  case peer.call(provider, key, probe.op, probe.arg) {
    Ok(outcome) -> probe.decode(outcome)
    Error(reason) -> Error(reason)
  }
}
