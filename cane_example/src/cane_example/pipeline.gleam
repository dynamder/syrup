//// Ordered stages of the multi-tenant checkout pipeline.

import cane/component/id
import cane_example/checkout
import cane_example/contracts
import cane_example/pricing
import cane_example/runtime
import cane_example/tenant
import cane_example/trace
import cane_example/warehouse
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

type Session {
  Session(
    tenant: tenant.Tenant,
    channels: trace.Channels,
    subjects: trace.Subjects,
  )
}

pub fn run(rt: runtime.Runtime) -> Nil {
  contract_self_check()
  let tenant_a = first_order(rt)
  let tenant_b = order_without_pricing(rt, tenant_a)
  late_pricing_provider(rt, tenant_b)
  let tenant_a = stock_hot_swap(rt, tenant_a)
  let tenant_a = degraded_pricing(rt, tenant_a)
  order_with_degraded_pricing(rt, tenant_a)
  stock_shortage(rt, tenant_a)
  Nil
}

fn contract_self_check() -> Nil {
  let assert Ok(check) = contracts.self_check()
  io.println(
    "[contracts] typed-boundary receipt="
    <> check.typed_receipt
    <> " custom-rejected="
    <> bool_text(check.custom_rejected)
    <> " wrong-type-rejected="
    <> bool_text(check.wrong_type_rejected),
  )
}

fn first_order(rt: runtime.Runtime) -> Session {
  let session =
    open_session(
      rt,
      "tenant-a",
      10,
      Some(pricing.Quoted(250)),
      checkout.Order("a-1", 2),
    )
  drain(session.subjects.ledger, 1)
  drain(session.subjects.progress, 3)
  drain_events(session.subjects.events, 3)
  io.println(
    "[tenant-a] order a-1 receipt="
    <> expect_receipt(
      rt,
      session.tenant.checkout_id,
      session.tenant.contracts,
      "a-1",
    ),
  )
  session
}

fn order_without_pricing(rt: runtime.Runtime, tenant_a: Session) -> Session {
  let session = open_session(rt, "tenant-b", 4, None, checkout.Order("b-1", 1))
  drain(session.subjects.ledger, 1)
  drain(session.subjects.progress, 3)
  drain_events(session.subjects.events, 2)
  io.println(
    "[tenant-b] order b-1 receipt="
    <> expect_receipt(
      rt,
      session.tenant.checkout_id,
      session.tenant.contracts,
      "b-1",
    ),
  )
  let stock_a =
    runtime.expect_lookup(
      rt,
      tenant_a.tenant.checkout_id,
      tenant_a.tenant.contracts.stock.name,
      contracts.decode_stock,
    )
  let stock_b =
    runtime.expect_lookup(
      rt,
      session.tenant.checkout_id,
      session.tenant.contracts.stock.name,
      contracts.decode_stock,
    )
  io.println(
    "[tenant-b] isolation key=stock tenant-a="
    <> int.to_string(stock_a)
    <> " tenant-b="
    <> int.to_string(stock_b),
  )
  session
}

fn late_pricing_provider(rt: runtime.Runtime, session: Session) -> Nil {
  let rules = session.tenant.contracts
  let late_price_id =
    runtime.insert(rt, pricing.schema(rules, pricing.Quoted(180)))
  drain(session.subjects.events, 1)
  runtime.retire(rt, late_price_id)
  drain(session.subjects.events, 1)
  let no_reload =
    runtime.expect_silent(session.subjects.ledger)
    && runtime.expect_silent(session.subjects.progress)
  io.println(
    "[tenant-b] order b-1 still active no-reload="
    <> bool_text(no_reload)
    <> " receipt="
    <> expect_receipt(rt, session.tenant.checkout_id, rules, "b-1"),
  )
}

fn stock_hot_swap(rt: runtime.Runtime, session: Session) -> Session {
  let rules = session.tenant.contracts
  let old_stock_id = session.tenant.stock_id
  let new_stock_id =
    runtime.replace(rt, old_stock_id, warehouse.schema(rules, 20))
  io.println(
    "[tenant-a] stock provider replaced old="
    <> id.format(old_stock_id)
    <> " new="
    <> id.format(new_stock_id),
  )
  drain(session.subjects.ledger, 2)
  drain(session.subjects.progress, 3)
  drain_events(session.subjects.events, 3)
  io.println(
    "[tenant-a] order a-1 re-order receipt="
    <> expect_receipt(rt, session.tenant.checkout_id, rules, "a-1"),
  )
  Session(
    ..session,
    tenant: tenant.Tenant(..session.tenant, stock_id: new_stock_id),
  )
}

fn degraded_pricing(rt: runtime.Runtime, session: Session) -> Session {
  let rules = session.tenant.contracts
  let old_price_id = case session.tenant.price_id {
    Some(price_id) -> price_id
    None -> panic as { "tenant-a is missing a pricing provider" }
  }
  let degraded_price_id =
    runtime.replace(rt, old_price_id, pricing.schema(rules, pricing.Degraded))
  io.println(
    "[tenant-a] price provider replaced old="
    <> id.format(old_price_id)
    <> " new="
    <> id.format(degraded_price_id),
  )
  drain(session.subjects.events, 2)
  Session(
    ..session,
    tenant: tenant.Tenant(..session.tenant, price_id: Some(degraded_price_id)),
  )
}

fn order_with_degraded_pricing(rt: runtime.Runtime, session: Session) -> Nil {
  let rules = session.tenant.contracts
  let order_id =
    runtime.insert(
      rt,
      checkout.schema(
        rules,
        "tenant-a",
        checkout.Order("a-2", 1),
        session.channels,
      ),
    )
  drain(session.subjects.ledger, 1)
  drain(session.subjects.progress, 3)
  drain_events(session.subjects.events, 3)
  io.println(
    "[tenant-a] order a-2 still active receipt="
    <> expect_receipt(rt, order_id, rules, "a-2"),
  )
}

fn stock_shortage(rt: runtime.Runtime, session: Session) -> Nil {
  let rules = session.tenant.contracts
  let _ =
    runtime.insert_expecting_failure(
      rt,
      checkout.schema(
        rules,
        "tenant-a",
        checkout.Order("a-3", 20),
        session.channels,
      ),
    )
  drain(session.subjects.ledger, 2)
  let absent =
    runtime.expect_absent(
      rt,
      session.tenant.checkout_id,
      contracts.receipt_for(rules, "a-3").name,
    )
  let remaining =
    runtime.expect_lookup(
      rt,
      session.tenant.checkout_id,
      rules.stock.name,
      contracts.decode_stock,
    )
  io.println(
    "[tenant-a] order a-3 failed=stock-shortage receipt-absent="
    <> bool_text(absent)
    <> " stock-unchanged="
    <> int.to_string(remaining),
  )
}

fn open_session(
  rt: runtime.Runtime,
  name: String,
  initial_stock: Int,
  pricing_plan: Option(pricing.Pricing),
  order: checkout.Order,
) -> Session {
  let #(subjects, channels) = runtime.open_channels()
  let wired =
    tenant.wire(rt, name, initial_stock, pricing_plan, order, channels)
  Session(tenant: wired, channels: channels, subjects: subjects)
}

fn expect_receipt(
  rt: runtime.Runtime,
  checkout_id: id.ComponentId,
  rules: contracts.Contracts,
  order_id: String,
) -> String {
  runtime.expect_lookup(
    rt,
    checkout_id,
    contracts.receipt_for(rules, order_id).name,
    contracts.decode_receipt,
  )
}

fn print_messages(messages: List(trace.Message)) -> Nil {
  case messages {
    [] -> Nil
    [message, ..rest] -> {
      io.println(trace.render(message))
      print_messages(rest)
    }
  }
}

fn drain(subject: process.Subject(trace.Message), count: Int) -> Nil {
  runtime.expect_many(subject, count)
  |> print_messages
}

fn drain_events(subject: process.Subject(trace.Message), count: Int) -> Nil {
  runtime.expect_many(subject, count)
  |> list.sort(fn(left, right) {
    string.compare(trace.sort_key(left), trace.sort_key(right))
  })
  |> print_messages
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}
