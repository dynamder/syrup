import cane/component/schema as cs
import cane/component/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import cane/component/yield
import cane/core
import cane/effect as eff
import cane/key.{
  type KeySchema, type Namespace, default_namespace, key_schema, named_namespace,
}
import cane/runtime/process
import gleam/dict
import gleam/dynamic
import gleam/option.{None, Some}
import support

fn schema(name: String, ops: List(String)) -> KeySchema {
  let assert Ok(schema) = key_schema(default_namespace(), name, ops)
  schema
}

fn named(name: String) -> Namespace {
  let assert Ok(namespace) = named_namespace(name)
  namespace
}

pub fn build_delegates_to_effect_builder_test() -> Nil {
  let dep_a = schema("dep-a", [])
  let dep_b = schema("dep-b", [])
  let out = schema("out-a", ["read", "write"])
  let namespace = named("scope")
  let respond = fn(value: Value) -> Result(OperationOutcome, String) {
    Ok(value)
  }
  let handler = cs.read(respond)
  let body = fn(_handle: yield.Handle) -> Nil { Nil }
  let via_component_schema =
    cs.new("widget")
    |> cs.in_namespace(namespace)
    |> cs.required([dep_a, dep_b])
    |> cs.provides([out])
    |> cs.operation(out, "read", handler)
    |> cs.start(body)
    |> cs.build()
  let via_effect =
    eff.schema("widget", fn() { yield.run(body) })
    |> eff.in_namespace(namespace)
    |> eff.required([dep_a.name, dep_b.name])
    |> eff.provides([out.name])
    |> eff.operation(out.name, "read", handler)
    |> eff.build()

  assert via_component_schema.namespace == namespace
  assert via_component_schema.name == "widget"
  assert via_component_schema.deps
    == [eff.Required("dep-a"), eff.Required("dep-b")]
  assert via_component_schema.provides == ["out-a"]
  assert via_component_schema.namespace == via_effect.namespace
  assert via_component_schema.name == via_effect.name
  assert via_component_schema.deps == via_effect.deps
  assert via_component_schema.provides == via_effect.provides
  assert dict.keys(via_component_schema.operations) == ["out-a"]
  assert dict.keys(via_effect.operations) == ["out-a"]

  let assert Ok(cs_ops) = dict.get(via_component_schema.operations, "out-a")
  let assert Ok(eff_ops) = dict.get(via_effect.operations, "out-a")
  assert dict.keys(cs_ops) == ["read"]
  assert dict.keys(eff_ops) == ["read"]

  let assert Ok(runtime_a) = core.start()
  support.insert_ok(runtime_a, None, via_component_schema)
  support.settle_ok(runtime_a)
  let assert Ok(runtime_b) = core.start()
  support.insert_ok(runtime_b, None, via_effect)
  support.settle_ok(runtime_b)
  Nil
}

pub fn key_schema_names_projected_into_schema_test() -> Nil {
  let source = schema("metrics", [])
  let sink = schema("report", ["emit"])
  let built =
    cs.new("projector")
    |> cs.required([source])
    |> cs.provides([sink])
    |> cs.operation(
      sink,
      "emit",
      cs.write(fn(_arg: OperationArg, value: Value) {
        Ok(#(value, dynamic.nil()))
      }),
    )
    |> cs.build()

  assert built.namespace == default_namespace()
  assert built.name == "projector"
  assert built.deps == [eff.Required("metrics")]
  assert built.provides == ["report"]
  assert dict.keys(built.operations) == ["report"]
  let assert Ok(ops) = dict.get(built.operations, "report")
  assert dict.keys(ops) == ["emit"]
  Nil
}

pub fn read_provider_observer_on_kernel_test() -> Nil {
  let counter = schema("counter", ["read"])
  let ready = schema("ready", [])
  let provider =
    cs.new("reader")
    |> cs.provides([counter])
    |> cs.operation(
      counter,
      "read",
      cs.read(fn(_value: Value) { Ok(process.to_dynamic(41)) }),
    )
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(counter, 7) })
      Nil
    })
    |> cs.build()
  let observer =
    cs.new("observer")
    |> cs.required([counter])
    |> cs.provides([ready])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let feedback =
        yield.yield(handle, fn() {
          eff.Call(counter.name, "read", dynamic.nil())
        })
      case eff.decode_outcome(support.decode_int, feedback) {
        Ok(answer) -> {
          let _ = yield.yield(handle, fn() { eff.provide(ready, answer) })
          Nil
        }
        Error(_) -> {
          let _ = yield.yield(handle, fn() { eff.Abort })
          Nil
        }
      }
    })
    |> cs.build()

  let assert Ok(handle) = core.start()
  let provider_id = support.insert_ok(handle, None, provider)
  let observer_id = support.insert_ok(handle, None, observer)
  support.assert_lookup_int(handle, observer_id, "ready", 41)
  support.assert_lookup_int(handle, provider_id, "counter", 7)
  support.settle_ok(handle)
  Nil
}

fn add_handler() -> OperationHandler {
  cs.write(fn(arg: OperationArg, current: Value) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    case support.decode_int(arg) {
      Error(reason) -> Error(reason)
      Ok(delta) ->
        case support.decode_int(current) {
          Error(reason) -> Error(reason)
          Ok(number) -> {
            let next = number + delta
            Ok(#(process.to_dynamic(next), process.to_dynamic(next)))
          }
        }
    }
  })
}

fn peek_handler() -> OperationHandler {
  cs.read(fn(current: Value) -> Result(OperationOutcome, String) {
    case support.decode_int(current) {
      Error(reason) -> Error(reason)
      Ok(number) -> Ok(process.to_dynamic(number * 10))
    }
  })
}

pub fn write_updates_and_read_keeps_value_on_kernel_test() -> Nil {
  let counter = schema("counter", ["bump", "peek"])
  let result = schema("result", [])
  let provider =
    cs.new("mutable")
    |> cs.provides([counter])
    |> cs.operation(counter, "bump", add_handler())
    |> cs.operation(counter, "peek", peek_handler())
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(counter, 1) })
      Nil
    })
    |> cs.build()
  let consumer =
    cs.new("reader")
    |> cs.required([counter])
    |> cs.provides([result])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let bump_feedback =
        yield.yield(handle, fn() {
          eff.Call(counter.name, "bump", process.to_dynamic(4))
        })
      case eff.decode_outcome(support.decode_int, bump_feedback) {
        Ok(_updated) -> {
          let peek_feedback =
            yield.yield(handle, fn() {
              eff.Call(counter.name, "peek", dynamic.nil())
            })
          case eff.decode_outcome(support.decode_int, peek_feedback) {
            Ok(peeked) -> {
              let _ = yield.yield(handle, fn() { eff.provide(result, peeked) })
              Nil
            }
            Error(_) -> {
              let _ = yield.yield(handle, fn() { eff.Abort })
              Nil
            }
          }
        }
        Error(_) -> {
          let _ = yield.yield(handle, fn() { eff.Abort })
          Nil
        }
      }
    })
    |> cs.build()

  let assert Ok(handle) = core.start()
  let provider_id = support.insert_ok(handle, None, provider)
  let consumer_id = support.insert_ok(handle, None, consumer)
  support.assert_lookup_int(handle, provider_id, "counter", 5)
  support.assert_lookup_int(handle, consumer_id, "result", 50)
  support.settle_ok(handle)
  Nil
}

pub fn handlers_reject_missing_binding_test() -> Nil {
  let read_handler = cs.read(fn(value: Value) { Ok(value) })
  let write_handler =
    cs.write(fn(_arg: OperationArg, value: Value) { Ok(#(value, value)) })

  assert read_handler(dynamic.nil(), None) == Error("binding missing")
  assert write_handler(dynamic.nil(), None) == Error("binding missing")
  Nil
}

pub fn build_without_start_completes_immediately_test() -> Nil {
  let built = cs.new("empty") |> cs.build()

  let assert Ok(handle) = core.start()
  support.insert_ok(handle, None, built)
  support.settle_ok(handle)
  Nil
}

pub fn later_operation_registration_wins_test() -> Nil {
  let value_key = schema("value", ["get"])
  let first = cs.read(fn(_value: Value) { Ok(process.to_dynamic("first")) })
  let second = cs.read(fn(_value: Value) { Ok(process.to_dynamic("second")) })
  let built =
    cs.new("duplicating")
    |> cs.provides([value_key])
    |> cs.operation(value_key, "get", first)
    |> cs.operation(value_key, "get", second)
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(value_key, 1) })
      Nil
    })
    |> cs.build()

  let assert Ok(ops) = dict.get(built.operations, value_key.name)
  assert dict.keys(ops) == ["get"]
  let assert Ok(handler) = dict.get(ops, "get")
  let assert Ok(#(_new_value, outcome)) =
    handler(dynamic.nil(), Some(process.to_dynamic(1)))
  assert support.decode_string(outcome) == Ok("second")
  Nil
}

fn bump_until_three(
  handle: yield.Handle,
  key: String,
  last: Int,
) -> Result(Int, Nil) {
  case last >= 3 {
    True -> Ok(last)
    False -> {
      let feedback =
        yield.yield(handle, fn() { eff.Call(key, "bump", dynamic.nil()) })
      case eff.decode_outcome(support.decode_int, feedback) {
        Ok(number) -> bump_until_three(handle, key, number)
        Error(_) -> Error(Nil)
      }
    }
  }
}

pub fn loop_and_branch_in_start_run_on_kernel_test() -> Nil {
  let counter = schema("counter", ["bump"])
  let ready = schema("ready", [])
  let provider = support.counter_schema(counter)
  let consumer =
    cs.new("counter-consumer")
    |> cs.required([counter])
    |> cs.provides([ready])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      case bump_until_three(handle, counter.name, 0) {
        Ok(number) -> {
          let _ = yield.yield(handle, fn() { eff.provide(ready, number) })
          Nil
        }
        Error(_) -> {
          let _ = yield.yield(handle, fn() { eff.Abort })
          Nil
        }
      }
    })
    |> cs.build()

  let assert Ok(handle) = core.start()
  let provider_id = support.insert_ok(handle, None, provider)
  let consumer_id = support.insert_ok(handle, None, consumer)
  support.assert_lookup_int(handle, consumer_id, "ready", 3)
  support.assert_lookup_int(handle, provider_id, "counter", 3)
  support.settle_ok(handle)
  Nil
}
