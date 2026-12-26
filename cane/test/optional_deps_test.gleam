import cane/component/id.{type ComponentId}
import cane/component/schema as cs
import cane/component/yield
import cane/core
import cane/effect as eff
import cane/key.{default_namespace, key_schema}
import cane/protocol
import cane/runtime/process
import gleam/dynamic
import gleam/list
import gleam/option.{None}
import gleam/string
import support

pub fn required_dependency_missing_keeps_component_inactive_test() -> Nil {
  let assert Ok(handle) = core.start()
  let schema =
    eff.schema("required-missing", fn() -> eff.Effect {
      support.provide_effect([#("own", dynamic.string("alive"))])
    })
    |> eff.required(["absent"])
    |> eff.provides(["own"])
    |> eff.build()
  let id = support.insert_ok(handle, None, schema)
  support.settle_stable(handle)
  support.assert_lookup_none(handle, id, "own")
}

pub fn optional_dependency_missing_starts_component_test() -> Nil {
  let assert Ok(handle) = core.start()
  let assert Ok(absent) = key_schema(default_namespace(), "absent", [])
  let assert Ok(own) = key_schema(default_namespace(), "own", [])
  let schema =
    cs.new("optional-missing")
    |> cs.optional([absent])
    |> cs.provides([own])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  assert schema.deps == [eff.Optional("absent")]
  let id = support.insert_ok(handle, None, schema)
  support.settle_stable(handle)
  support.assert_lookup_string(handle, id, "own", "alive")
}

pub fn optional_provider_retirement_keeps_dependent_active_test() -> Nil {
  let assert Ok(handle) = core.start()
  let provider_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("provider", [], [#("shared", dynamic.string("v"))]),
    )
  let dependent_schema =
    eff.schema("optional-dependent", fn() -> eff.Effect {
      support.provide_effect([#("own", dynamic.string("alive"))])
    })
    |> eff.optional(["shared"])
    |> eff.provides(["own"])
    |> eff.build()
  let dependent_id = support.insert_ok(handle, None, dependent_schema)
  support.assert_lookup_string(handle, dependent_id, "own", "alive")

  support.retire_ok(handle, provider_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, provider_id, "shared")
  support.assert_lookup_string(handle, dependent_id, "own", "alive")
}

pub fn required_provider_change_unloads_and_reloads_dependent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let events = process.new_ref()
  let provider_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("provider", [], [
        #("shared", dynamic.string("v1")),
      ]),
    )
  let dependent_schema =
    eff.schema("required-dependent", fn() -> eff.Effect {
      support.custom_then_done_effect(fn() -> dynamic.Dynamic {
        eff.register_undo(fn() -> Nil { process.send(events, "unloaded") })
        process.send(events, "loaded")
        dynamic.nil()
      })
    })
    |> eff.required(["shared"])
    |> eff.build()
  support.insert_ok(handle, None, dependent_schema)
  assert process.receive(events, 1000) == Ok("loaded")

  let assert Ok(replaced) =
    core.replace(
      handle,
      provider_id,
      support.provides_schema("provider", [], [
        #("shared", dynamic.string("v2")),
      ]),
    )
  assert replaced.errors == []
  assert process.receive(events, 1000) == Ok("unloaded")
  assert process.receive(events, 1000) == Ok("loaded")
  support.settle_stable(handle)
  support.assert_unknown(handle, provider_id, "shared")
  support.assert_lookup_string(handle, replaced.value, "shared", "v2")
}

pub fn effect_builder_required_and_optional_append_test() -> Nil {
  let built =
    eff.schema("appended", fn() -> eff.Effect { support.done() })
    |> eff.required(["first"])
    |> eff.required(["second"])
    |> eff.optional(["opt-a"])
    |> eff.optional(["opt-b"])
    |> eff.build()
  assert built.deps
    == [
      eff.Required("first"),
      eff.Required("second"),
      eff.Optional("opt-a"),
      eff.Optional("opt-b"),
    ]
  assert eff.required_keys(built.deps) == ["first", "second"]
  assert eff.optional_keys(built.deps) == ["opt-a", "opt-b"]
}

pub fn component_schema_builder_required_and_optional_append_test() -> Nil {
  let assert Ok(first) = key_schema(default_namespace(), "first", [])
  let assert Ok(second) = key_schema(default_namespace(), "second", [])
  let assert Ok(opt_a) = key_schema(default_namespace(), "opt-a", [])
  let assert Ok(opt_b) = key_schema(default_namespace(), "opt-b", [])
  let built =
    cs.new("appended")
    |> cs.required([first])
    |> cs.required([second])
    |> cs.optional([opt_a])
    |> cs.optional([opt_b])
    |> cs.build()
  assert built.deps
    == [
      eff.Required("first"),
      eff.Required("second"),
      eff.Optional("opt-a"),
      eff.Optional("opt-b"),
    ]
  assert eff.required_keys(built.deps) == ["first", "second"]
  assert eff.optional_keys(built.deps) == ["opt-a", "opt-b"]
}

fn await_provider_crash(
  handle: core.CoreHandle,
  provider_id: ComponentId,
  errors: List(protocol.EnvError),
  attempts: Int,
) -> List(protocol.EnvError) {
  case support.has_component_crash(errors, provider_id) || attempts <= 0 {
    True -> errors
    False -> {
      let delay: process.ActorRef(Nil) = process.new_ref()
      let _ = process.receive(delay, 20)
      case core.settle(handle) {
        Ok(outcome) ->
          await_provider_crash(
            handle,
            provider_id,
            list.append(errors, outcome.errors),
            attempts - 1,
          )
        Error(_) -> errors
      }
    }
  }
}

pub fn optional_dependency_missing_call_yields_unavailable_test() -> Nil {
  let assert Ok(handle) = core.start()
  let assert Ok(absent) =
    key_schema(default_namespace(), "call_absent", ["get"])
  let assert Ok(own) = key_schema(default_namespace(), "call_own", [])
  let feedbacks = process.new_ref()
  let schema =
    cs.new("optional-call-missing")
    |> cs.optional([absent])
    |> cs.provides([own])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let feedback =
        yield.yield(handle, fn() { eff.Call(absent.name, "get", dynamic.nil()) })
      process.send(feedbacks, feedback)
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  let id = support.insert_ok(handle, None, schema)
  let assert Ok(eff.Unavailable(reason)) = process.receive(feedbacks, 2000)
  assert reason == "optional dependency missing: " <> absent.name
  assert string.contains(reason, absent.name)
  support.settle_stable(handle)
  support.assert_lookup_string(handle, id, own.name, "alive")
}

pub fn optional_dependency_call_error_yields_unavailable_test() -> Nil {
  let assert Ok(handle) = core.start()
  let assert Ok(service) =
    key_schema(default_namespace(), "failing_opt", ["fail"])
  let assert Ok(own) = key_schema(default_namespace(), "failing_own", [])
  let feedbacks = process.new_ref()
  let provider =
    cs.new("failing-provider")
    |> cs.provides([service])
    |> cs.operation(service, "fail", cs.read(fn(_value) { Error("boom") }))
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(service, "v0") })
      Nil
    })
    |> cs.build()
  support.insert_ok(handle, None, provider)
  let dependent =
    cs.new("failing-dependent")
    |> cs.optional([service])
    |> cs.provides([own])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let feedback =
        yield.yield(handle, fn() {
          eff.Call(service.name, "fail", dynamic.nil())
        })
      process.send(feedbacks, feedback)
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  let id = support.insert_ok(handle, None, dependent)
  let assert Ok(eff.Unavailable(reason)) = process.receive(feedbacks, 2000)
  assert reason == "boom"
  support.settle_stable(handle)
  support.assert_lookup_string(handle, id, own.name, "alive")
}

pub fn optional_dependency_call_timeout_keeps_dependent_active_test() -> Nil {
  let assert Ok(handle) = core.start()
  let assert Ok(service) =
    key_schema(default_namespace(), "slow_opt", ["block"])
  let assert Ok(own) = key_schema(default_namespace(), "slow_own", [])
  let feedbacks = process.new_ref()
  let provider =
    cs.new("slow-provider")
    |> cs.provides([service])
    |> cs.operation(
      service,
      "block",
      cs.read(fn(_value) {
        let gate: process.ActorRef(Nil) = process.new_ref()
        let _ = process.receive(gate, 2000)
        Ok(dynamic.nil())
      }),
    )
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(service, "v0") })
      Nil
    })
    |> cs.build()
  let provider_id = support.insert_ok(handle, None, provider)
  let dependent =
    cs.new("slow-dependent")
    |> cs.optional([service])
    |> cs.provides([own])
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let feedback =
        yield.yield(handle, fn() {
          eff.Call(service.name, "block", dynamic.nil())
        })
      process.send(feedbacks, feedback)
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  let assert Ok(out) = core.insert(handle, None, dependent)
  let dependent_id = out.value
  let assert Ok(eff.Unavailable(reason)) = process.receive(feedbacks, 4000)
  assert reason == "timeout"
  let errors = await_provider_crash(handle, provider_id, out.errors, 100)
  assert support.has_component_crash(errors, provider_id)
  assert !support.has_call_failed(errors, dependent_id)
  support.assert_unknown(handle, provider_id, service.name)
  support.settle_stable(handle)
  support.assert_lookup_string(handle, dependent_id, own.name, "alive")
}
