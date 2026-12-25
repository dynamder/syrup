//// Human-runnable demo of the cane runtime using real OTP processes.

import cane/binding.{type KeySchema, type Value, default_namespace, key_schema}
import cane/core
import cane/effect.{type OperationHandler} as eff
import cane/runtime/process
import gleam/dynamic
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result

fn done() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Done, done())
  })
}

fn decode_string(data: dynamic.Dynamic) -> Result(String, String) {
  decode.run(data, decode.string)
  |> result.map_error(fn(_: List(decode.DecodeError)) -> String {
    "expected string"
  })
}

fn decode_int(data: dynamic.Dynamic) -> Result(Int, String) {
  decode.run(data, decode.int)
  |> result.map_error(fn(_: List(decode.DecodeError)) -> String {
    "expected int"
  })
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}

fn provide_effect(schema: KeySchema, value: a) -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Next(eff.provide(schema, value)), done())
  })
}

fn value_provider(schema: KeySchema, value: a) -> eff.ComponentSchema {
  eff.schema_for(
    schema,
    "provider-" <> schema.namespace <> "-" <> schema.name,
    [],
    fn() -> eff.Effect { provide_effect(schema, value) },
  )
}

fn read_handler(
  report: process.ActorRef(String),
  tag: String,
) -> OperationHandler {
  fn(_arg: dynamic.Dynamic, current: Option(Value)) -> Result(
    #(Value, Value),
    String,
  ) {
    process.send(report, tag)
    case current {
      Some(value) -> Ok(#(value, value))
      None -> Error("binding missing")
    }
  }
}

fn read_provider(
  schema: KeySchema,
  value: String,
  report: process.ActorRef(String),
) -> eff.ComponentSchema {
  eff.schema_for(schema, "service-" <> value, [], fn() -> eff.Effect {
    provide_effect(schema, value)
  })
  |> eff.with_operation(schema.name, "get", read_handler(report, value))
}

fn observer(service: KeySchema, observed: KeySchema) -> eff.ComponentSchema {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case eff.decode_outcome(decode_string, last) {
        Ok(text) -> #(eff.Next(eff.provide(observed, text)), done())
        Error(_) -> #(eff.Abort, done())
      }
    })
  eff.schema_for(observed, "observer", [service.name], fn() -> eff.Effect {
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Next(eff.Call(service.name, "get", dynamic.nil())), after)
    })
  })
}

fn instantiate_child(child: eff.ComponentSchema) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> #(
          eff.Next(eff.Provide("child_id", dynamic.int(child_id))),
          done(),
        )
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Next(eff.Instantiate(child)), after)
  })
}

fn insert(runtime: core.CoreHandle, schema: eff.ComponentSchema) -> Int {
  let assert Ok(outcome) = core.insert(runtime, None, schema)
  assert outcome.errors == []
  outcome.value
}

fn lookup_value(
  decoder: fn(Value) -> Result(a, String),
  runtime: core.CoreHandle,
  caller: Int,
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

  let greeting = key_schema(default_namespace, "greeting", ["get"])
  let greeting_observed = key_schema(default_namespace, "greeting_observed", [])
  let _ = insert(runtime, read_provider(greeting, "hello", process.new_ref()))
  let observer_id = insert(runtime, observer(greeting, greeting_observed))
  let observed =
    lookup_value(decode_string, runtime, observer_id, greeting_observed.name)
  process.println(
    "[typed contract] namespace="
    <> greeting.namespace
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

  let child_schema_key = key_schema("child-space", "child_value", [])
  let child_schema = value_provider(child_schema_key, "child-ok")
  let parent_schema =
    eff.schema("parent", [], ["child_id"], fn() -> eff.Effect {
      instantiate_child(child_schema)
    })
  let parent_id = insert(runtime, parent_schema)
  let child_id = lookup_value(decode_int, runtime, parent_id, "child_id")
  let child_value =
    lookup_value(decode_string, runtime, child_id, child_schema_key.name)
  process.println("[dynamic child] value=" <> child_value)

  let contract_a = key_schema("tenant-a", "db", [])
  let contract_b = key_schema("tenant-b", "db", [])
  let _ = insert(runtime, value_provider(contract_a, "A"))
  let _ = insert(runtime, value_provider(contract_b, "B"))
  let dep_a =
    insert(runtime, eff.schema_in("tenant-a", "dep-a", ["db"], [], done))
  let dep_b =
    insert(runtime, eff.schema_in("tenant-b", "dep-b", ["db"], [], done))
  let seen_a = lookup_value(decode_string, runtime, dep_a, "db")
  let seen_b = lookup_value(decode_string, runtime, dep_b, "db")
  process.println(
    "[namespace isolation] tenant-a=" <> seen_a <> " tenant-b=" <> seen_b,
  )

  let reads = process.new_ref()
  let backend = key_schema(default_namespace, "backend", ["get"])
  let backend_seen = key_schema(default_namespace, "backend_seen", [])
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
