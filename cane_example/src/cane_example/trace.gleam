//// Trace messages, channel bundles, and rendering for the example pipeline.

import cane/runtime/process as cane_process
import gleam/erlang/process
import gleam/int
import gleam/option.{type Option, None, Some}

pub type Message {
  PaymentCharged(
    tenant: String,
    order: String,
    reference: String,
    quantity: Int,
  )
  PaymentRefunded(
    tenant: String,
    order: String,
    reference: String,
    quantity: Int,
  )
  StockReserved(tenant: String, order: String, quantity: Int, remaining: Int)
  PriceApplied(
    tenant: String,
    order: String,
    unit_price: Int,
    source: String,
    reason: Option(String),
  )
  ShipmentSpawned(tenant: String, order: String, child: String)
  DependencyAdded(
    tenant: String,
    order: String,
    key: String,
    op: String,
    result: Result(String, String),
  )
  DependencyRemoved(tenant: String, order: String, key: String)
}

pub type Channels {
  Channels(
    ledger: cane_process.ActorRef(Message),
    progress: cane_process.ActorRef(Message),
    events: cane_process.ActorRef(Message),
  )
}

pub type Subjects {
  Subjects(
    ledger: process.Subject(Message),
    progress: process.Subject(Message),
    events: process.Subject(Message),
  )
}

pub fn render(message: Message) -> String {
  case message {
    PaymentCharged(tenant, order, reference, quantity) ->
      label(tenant, order)
      <> " payment charged ref="
      <> reference
      <> " qty="
      <> int.to_string(quantity)
    PaymentRefunded(tenant, order, reference, quantity) ->
      label(tenant, order)
      <> " payment refunded ref="
      <> reference
      <> " qty="
      <> int.to_string(quantity)
    StockReserved(tenant, order, quantity, remaining) ->
      label(tenant, order)
      <> " stock reserved qty="
      <> int.to_string(quantity)
      <> " remaining="
      <> int.to_string(remaining)
    PriceApplied(tenant, order, unit_price, source, reason) ->
      label(tenant, order)
      <> " price unit="
      <> int.to_string(unit_price)
      <> " source="
      <> source
      <> reason_text(reason)
    ShipmentSpawned(tenant, order, child) ->
      label(tenant, order) <> " shipment spawned child=" <> child
    DependencyAdded(tenant, order, key, op, result) ->
      label(tenant, order)
      <> " dependency added key="
      <> key
      <> " op="
      <> op
      <> " result="
      <> result_text(result)
    DependencyRemoved(tenant, order, key) ->
      label(tenant, order) <> " dependency removed key=" <> key
  }
}

pub fn sort_key(message: Message) -> String {
  case message {
    DependencyRemoved(_, _, key) -> "0:" <> key
    DependencyAdded(_, _, key, _, _) -> "1:" <> key
    _ -> "9"
  }
}

fn label(tenant: String, order: String) -> String {
  "[" <> tenant <> "] order " <> order
}

fn reason_text(reason: Option(String)) -> String {
  case reason {
    Some(text) -> " reason=" <> text
    None -> ""
  }
}

fn result_text(result: Result(String, String)) -> String {
  case result {
    Ok(value) -> "ok(" <> value <> ")"
    Error(reason) -> "error(" <> reason <> ")"
  }
}
