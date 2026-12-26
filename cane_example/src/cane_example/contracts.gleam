//// Typed key contracts and decoders for one tenant namespace.

import cane/component/symbol_table.{type Value}
import cane/effect as eff
import cane/key.{
  type Key, type KeySchema, type Namespace, key_schema, named_namespace,
}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/result

pub type Contracts {
  Contracts(namespace: Namespace, stock: KeySchema, price: KeySchema)
}

pub type SelfCheck {
  SelfCheck(
    typed_receipt: String,
    custom_rejected: Bool,
    wrong_type_rejected: Bool,
  )
}

pub type Probe {
  Probe(
    op: String,
    arg: dynamic.Dynamic,
    decode: fn(Value) -> Result(String, String),
  )
}

pub fn for_tenant(name: String) -> Contracts {
  let namespace = tenant_namespace(name)
  Contracts(
    namespace: namespace,
    stock: key(namespace, "stock", ["level", "reserve"]),
    price: key(namespace, "price", ["quote"]),
  )
}

pub fn shipment_for(rules: Contracts, order_id: String) -> KeySchema {
  key(rules.namespace, "shipment-" <> order_id, ["track"])
}

pub fn receipt_for(rules: Contracts, order_id: String) -> KeySchema {
  key(rules.namespace, "receipt-" <> order_id, [])
}

pub fn probe(
  rules: Contracts,
  order_id: String,
  quantity: Int,
  key: Key,
) -> Result(Probe, String) {
  let candidates = [
    #(rules.stock.name, "level", dynamic.nil(), fn(value: Value) {
      decode_stock(value) |> result.map(int.to_string)
    }),
    #(rules.price.name, "quote", dynamic.int(quantity), fn(value: Value) {
      decode_price(value) |> result.map(int.to_string)
    }),
    #(
      shipment_for(rules, order_id).name,
      "track",
      dynamic.nil(),
      fn(value: Value) { decode_shipment(value) },
    ),
  ]
  case
    list.find(candidates, fn(candidate) {
      let #(name, _, _, _) = candidate
      name == key
    })
  {
    Ok(#(_, op, arg, decode)) -> Ok(Probe(op: op, arg: arg, decode: decode))
    Error(_) -> Error("unknown dependency: " <> key)
  }
}

pub fn decode_stock(value: Value) -> Result(Int, String) {
  decode_int("stock", value)
}

pub fn decode_price(value: Value) -> Result(Int, String) {
  decode_int("price", value)
}

pub fn decode_quantity(value: Value) -> Result(Int, String) {
  decode_int("quantity", value)
}

pub fn decode_receipt(value: Value) -> Result(String, String) {
  decode_text("receipt", value)
}

pub fn decode_shipment(value: Value) -> Result(String, String) {
  decode_text("shipment", value)
}

pub fn decode_payment_reference(
  feedback: eff.EffectFeedback,
) -> Result(String, String) {
  case feedback {
    eff.Custom(value) -> decode_text("payment reference", value)
    _ -> Error("expected custom payment feedback")
  }
}

pub fn self_check() -> Result(SelfCheck, String) {
  use typed_receipt <- result.try(
    decode_receipt(dynamic.string("receipt-check")),
  )
  let custom_rejected = case
    eff.decode_outcome(
      decode_receipt,
      eff.Custom(dynamic.string(typed_receipt)),
    )
  {
    Error(_) -> True
    Ok(_) -> False
  }
  let wrong_type_rejected = case decode_stock(dynamic.string("not-an-int")) {
    Error(_) -> True
    Ok(_) -> False
  }
  Ok(SelfCheck(
    typed_receipt: typed_receipt,
    custom_rejected: custom_rejected,
    wrong_type_rejected: wrong_type_rejected,
  ))
}

fn tenant_namespace(name: String) -> Namespace {
  let assert Ok(namespace) = named_namespace(name)
  namespace
}

fn key(namespace: Namespace, name: String, ops: List(String)) -> KeySchema {
  let assert Ok(schema) = key_schema(namespace, name, ops)
  schema
}

fn decode_int(label: String, value: Value) -> Result(Int, String) {
  decode.run(value, decode.int)
  |> result.map_error(fn(_) { "expected int for " <> label })
}

fn decode_text(label: String, value: Value) -> Result(String, String) {
  decode.run(value, decode.string)
  |> result.map_error(fn(_) { "expected string for " <> label })
}
