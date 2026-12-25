//// Human-runnable demo of the cane runtime using real OTP processes.

import cane/component_id
import cane/component_schema as cs
import cane/core
import cane/effect as eff
import cane/key.{
  type KeySchema, default_namespace, key_schema, named_namespace,
  namespace_label,
}
import cane/runtime/process
import cane/symbol_table.{type Value}
import cane/yield.{type Handle, yield}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleam/result

fn decode_string(data: dynamic.Dynamic) -> Result(String, String) {
  decode.run(data, decode.string)
  |> result.map_error(fn(_: List(decode.DecodeError)) -> String {
    "expected string"
  })
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}

fn value_provider(schema: KeySchema, value: a) -> eff.ComponentSchema {
  cs.new("provider-" <> namespace_label(schema.namespace) <> "-" <> schema.name)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, value) })
    Nil
  })
  |> cs.build()
}

fn read_provider(
  schema: KeySchema,
  value: String,
  report: process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("service-" <> value)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.operation(
    schema,
    "get",
    cs.read(fn(current: Value) {
      process.send(report, value)
      Ok(current)
    }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, value) })
    Nil
  })
  |> cs.build()
}

fn observer(service: KeySchema, observed: KeySchema) -> eff.ComponentSchema {
  cs.new("observer")
  |> cs.in_namespace(observed.namespace)
  |> cs.requires([service])
  |> cs.provides([observed])
  |> cs.start(fn(handle: Handle) -> Nil {
    let feedback =
      yield(handle, fn() { eff.Call(service.name, "get", dynamic.nil()) })
    case eff.decode_outcome(decode_string, feedback) {
      Ok(text) -> {
        let _ = yield(handle, fn() { eff.provide(observed, text) })
        Nil
      }
      Error(_) -> {
        let _ = yield(handle, fn() { eff.Abort })
        Nil
      }
    }
  })
  |> cs.build()
}

fn instantiate_child(
  child: eff.ComponentSchema,
  report: process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("parent")
  |> cs.start(fn(handle: Handle) -> Nil {
    let feedback = yield(handle, fn() { eff.Instantiate(child) })
    case feedback {
      eff.Component(child_id) -> {
        process.send(report, component_id.format(child_id))
        Nil
      }
      _ -> {
        let _ = yield(handle, fn() { eff.Abort })
        Nil
      }
    }
  })
  |> cs.build()
}

fn insert(
  runtime: core.CoreHandle,
  schema: eff.ComponentSchema,
) -> component_id.ComponentId {
  let assert Ok(outcome) = core.insert(runtime, None, schema)
  assert outcome.errors == []
  outcome.value
}

fn lookup_value(
  decoder: fn(Value) -> Result(a, String),
  runtime: core.CoreHandle,
  caller: component_id.ComponentId,
  key_name: String,
) -> a {
  let assert Ok(outcome) = core.lookup(runtime, caller, key_name)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  let assert Ok(decoded) = decoder(value)
  decoded
}

pub fn main() -> Nil {
  process.println("=== cane runtime demo ===")
  let assert Ok(runtime) = core.start()

  let assert Ok(greeting) = key_schema(default_namespace(), "greeting", ["get"])
  let assert Ok(greeting_observed) =
    key_schema(default_namespace(), "greeting_observed", [])
  let _ = insert(runtime, read_provider(greeting, "hello", process.new_ref()))
  let observer_id = insert(runtime, observer(greeting, greeting_observed))
  let observed =
    lookup_value(decode_string, runtime, observer_id, greeting_observed.name)
  process.println(
    "[typed contract] namespace="
    <> namespace_label(greeting.namespace)
    <> " key="
    <> greeting.name,
  )
  let custom_decoded = case
    eff.decode_outcome(decode_string, eff.Custom(dynamic.string("hello")))
  {
    Error(_) -> False
    Ok(_) -> True
  }
  process.println(
    "[typed contract] custom-outcome-decoded=" <> bool_text(custom_decoded),
  )
  process.println("[provider+call] observer=" <> observed)

  let assert Ok(child_space) = named_namespace("child-space")
  let assert Ok(child_value_key) =
    key_schema(child_space, "child_value", ["get"])
  let assert Ok(child_observed_key) =
    key_schema(child_space, "child_observed", [])
  let child_schema =
    read_provider(child_value_key, "child-ok", process.new_ref())
  let child_report = process.new_ref()
  let parent_schema = instantiate_child(child_schema, child_report)
  let _ = insert(runtime, parent_schema)
  let child_observer_id =
    insert(runtime, observer(child_value_key, child_observed_key))
  let child_value =
    lookup_value(
      decode_string,
      runtime,
      child_observer_id,
      child_observed_key.name,
    )
  let assert Ok(child_label) = process.receive(child_report, 1000)
  process.println(
    "[dynamic child] id=" <> child_label <> " value=" <> child_value,
  )

  let assert Ok(tenant_a) = named_namespace("tenant-a")
  let assert Ok(tenant_b) = named_namespace("tenant-b")
  let assert Ok(contract_a) = key_schema(tenant_a, "db", [])
  let assert Ok(contract_b) = key_schema(tenant_b, "db", [])
  let _ = insert(runtime, value_provider(contract_a, "A"))
  let _ = insert(runtime, value_provider(contract_b, "B"))
  let dep_a =
    insert(
      runtime,
      cs.new("dep-a")
        |> cs.in_namespace(tenant_a)
        |> cs.requires([contract_a])
        |> cs.build(),
    )
  let dep_b =
    insert(
      runtime,
      cs.new("dep-b")
        |> cs.in_namespace(tenant_b)
        |> cs.requires([contract_b])
        |> cs.build(),
    )
  let seen_a = lookup_value(decode_string, runtime, dep_a, "db")
  let seen_b = lookup_value(decode_string, runtime, dep_b, "db")
  process.println(
    "[namespace isolation] tenant-a=" <> seen_a <> " tenant-b=" <> seen_b,
  )

  let reads = process.new_ref()
  let assert Ok(backend) = key_schema(default_namespace(), "backend", ["get"])
  let assert Ok(backend_seen) =
    key_schema(default_namespace(), "backend_seen", [])
  let old_id = insert(runtime, read_provider(backend, "v1", reads))
  let backend_observer = insert(runtime, observer(backend, backend_seen))
  let before =
    lookup_value(decode_string, runtime, backend_observer, backend_seen.name)
  assert process.receive(reads, 1000) == Ok("v1")
  let assert Ok(replaced) =
    core.replace(runtime, old_id, read_provider(backend, "v2", reads))
  assert replaced.errors == []
  let after =
    lookup_value(decode_string, runtime, backend_observer, backend_seen.name)
  assert process.receive(reads, 1000) == Ok("v2")
  let old_removed = case core.lookup(runtime, old_id, "backend") {
    Error(_) -> True
    Ok(_) -> False
  }
  process.println(
    "[replacement] before="
    <> before
    <> " after="
    <> after
    <> " old-removed="
    <> bool_text(old_removed),
  )

  process.println("=== demo complete ===")
  Nil
}
