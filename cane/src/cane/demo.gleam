//// Human-runnable demo of the cane runtime using real OTP processes.

import cane/core
import cane/effect as eff
import cane/key
import cane/runtime/ffi
import cane/step_result as sr
import gleam/dynamic
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleam/result

fn done() -> eff.Effect {
  eff.Effect(fn(_) { #(eff.Done, done()) })
}

fn decode_string(data: dynamic.Dynamic) -> Result(String, String) {
  decode.run(data, decode.string)
  |> result.map_error(fn(_) { "expected string" })
}

fn decode_int(data: dynamic.Dynamic) -> Result(Int, String) {
  decode.run(data, decode.int)
  |> result.map_error(fn(_) { "expected int" })
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}

fn provide_effect(contract: key.KeyContract(a), value: a) -> eff.Effect {
  eff.Effect(fn(_) { #(eff.Next(key.provide(contract, value)), done()) })
}

fn value_provider(
  contract: key.KeyContract(a),
  value: a,
) -> eff.ComponentSchema {
  key.schema(
    contract,
    "provider-" <> key.namespace_of(contract) <> "-" <> key.key_of(contract),
    [],
    fn() { provide_effect(contract, value) },
  )
}

fn read_handler(report: ffi.Subject(String), tag: String) {
  fn(_key, op, _arg, current) {
    case op {
      "get" -> {
        ffi.send(report, tag)
        case current {
          Some(value) -> Ok(#(value, value))
          None -> Error("binding missing")
        }
      }
      _ -> Error("unknown op")
    }
  }
}

fn read_provider(
  contract: key.KeyContract(String),
  value: String,
  report: ffi.Subject(String),
) -> eff.ComponentSchema {
  key.schema(contract, "service-" <> value, [], fn() {
    provide_effect(contract, value)
  })
  |> eff.with_operation(read_handler(report, value))
}

fn observer(
  service: key.KeyContract(String),
  observed: key.KeyContract(String),
) -> eff.ComponentSchema {
  let after =
    eff.Effect(fn(last) {
      case key.decode_outcome(service, last) {
        Ok(text) -> #(eff.Next(key.provide(observed, text)), done())
        Error(_) -> #(eff.Abort, done())
      }
    })
  key.schema(observed, "observer", [key.key_of(service)], fn() {
    eff.Effect(fn(_) {
      #(eff.Next(eff.Operate(key.key_of(service), "get", dynamic.nil())), after)
    })
  })
}

fn instantiate_child(child: eff.ComponentSchema) -> eff.Effect {
  let after =
    eff.Effect(fn(last) {
      case last {
        sr.Component(child_id) -> #(
          eff.Next(eff.Provide("child_id", dynamic.int(child_id))),
          done(),
        )
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_) { #(eff.Next(eff.Instantiate(child)), after) })
}

fn insert(runtime: core.CoreHandle, schema: eff.ComponentSchema) -> Int {
  let assert Ok(outcome) = core.insert(runtime, None, schema)
  assert outcome.errors == []
  outcome.value
}

fn lookup_value(
  contract: key.KeyContract(a),
  runtime: core.CoreHandle,
  caller: Int,
  key_name: String,
) -> a {
  let assert Ok(outcome) = core.lookup(runtime, caller, key_name)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  let assert Ok(decoded) = key.decode(contract, value)
  decoded
}

pub fn main() -> Nil {
  ffi.println("=== cane runtime demo ===")
  let assert Ok(runtime) = core.start()

  let greeting = key.default_contract("greeting", ["get"], decode_string)
  let greeting_observed =
    key.default_contract("greeting_observed", [], decode_string)
  let _ = insert(runtime, read_provider(greeting, "hello", ffi.new_subject()))
  let observer_id = insert(runtime, observer(greeting, greeting_observed))
  let observed =
    lookup_value(
      greeting_observed,
      runtime,
      observer_id,
      key.key_of(greeting_observed),
    )
  ffi.println(
    "[typed contract] namespace="
    <> key.namespace_of(greeting)
    <> " key="
    <> key.key_of(greeting),
  )
  let custom_decoded = case
    key.decode_outcome(greeting, sr.Custom(dynamic.string("hello")))
  {
    Error(_) -> False
    Ok(_) -> True
  }
  ffi.println(
    "[typed contract] custom-outcome-decoded=" <> bool_text(custom_decoded),
  )
  ffi.println("[provider+operate] observer=" <> observed)

  let child_contract =
    key.contract("child-space", "child_value", [], decode_string)
  let child_schema = value_provider(child_contract, "child-ok")
  let parent_schema =
    eff.schema("parent", [], ["child_id"], fn() {
      instantiate_child(child_schema)
    })
  let parent_id = insert(runtime, parent_schema)
  let child_id_contract = key.default_contract("child_id", [], decode_int)
  let child_id = lookup_value(child_id_contract, runtime, parent_id, "child_id")
  let child_value =
    lookup_value(child_contract, runtime, child_id, key.key_of(child_contract))
  ffi.println("[dynamic child] value=" <> child_value)

  let contract_a = key.contract("tenant-a", "db", [], decode_string)
  let contract_b = key.contract("tenant-b", "db", [], decode_string)
  let _ = insert(runtime, value_provider(contract_a, "A"))
  let _ = insert(runtime, value_provider(contract_b, "B"))
  let dep_a =
    insert(runtime, eff.schema_in("tenant-a", "dep-a", ["db"], [], done))
  let dep_b =
    insert(runtime, eff.schema_in("tenant-b", "dep-b", ["db"], [], done))
  let seen_a = lookup_value(contract_a, runtime, dep_a, "db")
  let seen_b = lookup_value(contract_b, runtime, dep_b, "db")
  ffi.println(
    "[namespace isolation] tenant-a=" <> seen_a <> " tenant-b=" <> seen_b,
  )

  let reads = ffi.new_subject()
  let backend = key.default_contract("backend", ["get"], decode_string)
  let backend_seen = key.default_contract("backend_seen", [], decode_string)
  let old_id = insert(runtime, read_provider(backend, "v1", reads))
  let backend_observer = insert(runtime, observer(backend, backend_seen))
  let before =
    lookup_value(
      backend_seen,
      runtime,
      backend_observer,
      key.key_of(backend_seen),
    )
  assert ffi.receive(reads, 1000) == Ok("v1")
  let assert Ok(replaced) =
    core.replace(runtime, old_id, read_provider(backend, "v2", reads))
  assert replaced.errors == []
  let after =
    lookup_value(
      backend_seen,
      runtime,
      backend_observer,
      key.key_of(backend_seen),
    )
  assert ffi.receive(reads, 1000) == Ok("v2")
  let old_removed = case core.lookup(runtime, old_id, "backend") {
    Error(_) -> True
    Ok(_) -> False
  }
  ffi.println(
    "[replacement] before="
    <> before
    <> " after="
    <> after
    <> " old-removed="
    <> bool_text(old_removed),
  )

  ffi.println("=== demo complete ===")
  Nil
}
