import cane/component_schema as cs
import cane/core
import cane/effect as eff
import cane/key.{default_namespace, key_schema}
import cane/runtime/process
import cane/yield
import gleam/dynamic
import gleam/option.{None}
import support

pub fn required_dependency_missing_keeps_component_inactive_test() -> Nil {
  let assert Ok(handle) = core.start()
  let schema =
    eff.schema("required-missing", fn() -> eff.Effect {
      support.provide_effect([#("own", dynamic.string("alive"))])
    })
    |> eff.requires(["absent"])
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
  assert schema.deps == []
  assert schema.optional_deps == ["absent"]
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
    |> eff.requires(["shared"])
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
