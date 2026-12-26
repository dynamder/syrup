import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{
  type OperationArg, type OperationOutcome, type Value,
}
import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/process
import cane/supervisor
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn same_handler(
  _arg: OperationArg,
  current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  let value = case current {
    Some(current_value) -> current_value
    None -> dynamic.string("")
  }
  Ok(#(value, dynamic.string("logical-error")))
}

fn panic_handler(
  _arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  panic as "provider-boom"
}

fn boom_handler(
  _arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  Error("boom")
}

fn with_db_operations(
  builder: eff.SchemaBuilder,
  key: String,
) -> eff.SchemaBuilder {
  builder
  |> eff.operation(key, "set", support.set_handler)
  |> eff.operation(key, "same", same_handler)
  |> eff.operation(key, "fail", support.fail_handler)
  |> eff.operation(key, "panic", panic_handler)
}

fn provider_schema(key: String, initial: String) -> eff.ComponentSchema {
  eff.schema("db", fn() -> eff.Effect {
    support.provide_effect([#(key, dynamic.string(initial))])
  })
  |> eff.provides([key])
  |> with_db_operations(key)
  |> eff.build()
}

fn call_once(key: String, op: String, arg: OperationArg) -> eff.Effect {
  support.once(eff.Call(key:, op:, arg:))
}

fn call_record_outcome(
  key: String,
  op: String,
  arg: OperationArg,
  outcome_key: String,
) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Value(outcome) -> #(
          eff.Provide(outcome_key, outcome),
          support.done(),
        )
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Call(key:, op:, arg:), after)
  })
}

fn provide_then_call(
  key: String,
  initial: Value,
  op: String,
  arg: OperationArg,
) -> eff.Effect {
  let remaining = support.once(eff.Call(key:, op:, arg:))
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Provide(key, initial), remaining)
  })
}

pub fn call_updates_provider_table_and_feeds_outcome_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let provider_id =
    support.insert_ok(core_handle, None, provider_schema("db", "v0"))
  let observer_id =
    support.insert_ok(core_handle, None, support.schema_done("obs", ["db"], []))

  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_record_outcome("db", "set", dynamic.string("v1"), "seen")
    })
    |> eff.required(["db"])
    |> eff.provides(["seen"])
    |> eff.build()
  let caller_id = support.insert_ok(core_handle, None, caller_schema)

  support.assert_lookup_string(core_handle, provider_id, "db", "v1")
  support.assert_lookup_string(core_handle, observer_id, "db", "v1")
  support.assert_lookup_string(core_handle, caller_id, "seen", "set")

  let logical_schema =
    eff.schema("logical", fn() -> eff.Effect {
      call_record_outcome("db", "same", dynamic.string("x"), "log")
    })
    |> eff.required(["db"])
    |> eff.provides(["log"])
    |> eff.build()
  let logical_id = support.insert_ok(core_handle, None, logical_schema)
  support.assert_lookup_string(core_handle, logical_id, "db", "v1")
  support.assert_lookup_string(core_handle, logical_id, "log", "logical-error")
}

pub fn own_key_call_updates_local_table_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let schema =
    eff.schema("self", fn() -> eff.Effect {
      provide_then_call("k", dynamic.string("v0"), "set", dynamic.string("v1"))
    })
    |> eff.provides(["k"])
    |> with_db_operations("k")
    |> eff.build()
  let id = support.insert_ok(core_handle, None, schema)
  support.assert_lookup_string(core_handle, id, "k", "v1")
}

pub fn handler_error_unloads_caller_and_reports_error_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let provider_id =
    support.insert_ok(core_handle, None, provider_schema("db", "v0"))
  let caller_schema =
    eff.schema("bad", fn() -> eff.Effect {
      call_once("db", "fail", dynamic.string("x"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors
    == [
      protocol.CallFailed(caller_out.value, "db", "rejected"),
    ]
  let caller_id = caller_out.value
  support.assert_lookup_none(core_handle, caller_id, "db")
  support.assert_lookup_string(core_handle, provider_id, "db", "v0")
}

pub fn infrastructure_errors_unload_caller_and_report_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let no_handler =
    eff.schema("plain", fn() -> eff.Effect {
      support.provide_effect([#("db", dynamic.string("v0"))])
    })
    |> eff.provides(["db"])
    |> eff.build()
  let plain_id = support.insert_ok(core_handle, None, no_handler)
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors
    == [
      protocol.CallFailed(caller_out.value, "db", "operation handler missing"),
    ]

  let missing_schema =
    eff.schema("missing", fn() -> eff.Effect {
      call_once("absent", "set", dynamic.string("x"))
    })
    |> eff.build()
  let assert Ok(missing_out) = core.insert(core_handle, None, missing_schema)
  assert missing_out.errors
    == [
      protocol.CallProviderMissing(missing_out.value, "absent"),
    ]
  support.assert_lookup_string(core_handle, plain_id, "db", "v0")
}

pub fn foreign_restore_on_retire_restores_provider_value_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  support.insert_ok(core_handle, None, provider_schema("db", "v0"))
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let caller_id = support.insert_ok(core_handle, None, caller_schema)
  support.assert_lookup_string(core_handle, caller_id, "db", "v1")

  support.retire_ok(core_handle, caller_id)
  support.settle_stable(core_handle)

  let observer_id =
    support.insert_ok(core_handle, None, support.schema_done("obs", ["db"], []))
  support.assert_lookup_string(core_handle, observer_id, "db", "v0")
}

pub fn provider_crash_converges_and_core_stays_usable_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let provider_id =
    support.insert_ok(core_handle, None, provider_schema("db", "v0"))
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "panic", dynamic.string("x"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  let caller_id = caller_out.value
  assert support.has_call_failed(caller_out.errors, caller_id)
  assert support.has_component_crash(caller_out.errors, provider_id)

  support.assert_unknown(core_handle, provider_id, "db")
  support.assert_lookup_none(core_handle, caller_id, "db")
  support.settle_stable(core_handle)

  let other_schema =
    eff.schema("other", fn() -> eff.Effect {
      support.provide_effect([#("other", dynamic.string("ok"))])
    })
    |> eff.provides(["other"])
    |> eff.build()
  let other_id = support.insert_ok(core_handle, None, other_schema)
  support.assert_lookup_string(core_handle, other_id, "other", "ok")
}

pub fn effect_panic_surfaces_as_crash_and_converges_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let exploding =
    eff.schema("exploding", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        panic as "effect-boom"
      })
    })
    |> eff.build()
  let assert Ok(out) = core.insert(core_handle, None, exploding)
  let crashed_id = out.value
  assert support.has_component_crash(out.errors, crashed_id)
  support.assert_unknown(core_handle, crashed_id, "any")
  support.settle_stable(core_handle)

  let other =
    support.provides_schema("ok", [], [#("ok", dynamic.string("yes"))])
  let other_id = support.insert_ok(core_handle, None, other)
  support.assert_lookup_string(core_handle, other_id, "ok", "yes")
}

pub fn crashed_provider_foreign_undo_reports_missing_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let provider_id =
    support.insert_ok(core_handle, None, provider_schema("db", "v0"))
  let holder_schema =
    eff.schema("holder", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let holder_id = support.insert_ok(core_handle, None, holder_schema)
  let trigger_schema =
    eff.schema("trigger", fn() -> eff.Effect {
      call_once("db", "panic", dynamic.string("x"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let assert Ok(trigger_out) = core.insert(core_handle, None, trigger_schema)
  let trigger_id = trigger_out.value
  let assert Ok(settled) = core.settle(core_handle)
  let errors = list.append(trigger_out.errors, settled.errors)
  assert support.has_component_crash(errors, provider_id)
  assert support.has_call_failed(errors, trigger_id)
  assert support.has_undo_provider_missing(errors, provider_id)
  support.assert_lookup_none(core_handle, holder_id, "db")
}

pub fn graceful_retire_reports_no_crash_test() -> Nil {
  let assert Ok(supervised) = supervisor.start()
  let core_handle = supervised.core
  let provider = support.provides_schema("p", [], [#("k", dynamic.string("v"))])
  let provider_id = support.insert_ok(core_handle, None, provider)
  let dependent = support.schema_done("dep", ["k"], [])
  let dependent_id = support.insert_ok(core_handle, None, dependent)

  support.retire_ok(core_handle, dependent_id)
  support.retire_ok(core_handle, provider_id)
  support.settle_stable(core_handle)
  support.settle_ok(core_handle)
  supervisor.stop(supervised)
}

pub fn call_timeout_kills_provider_and_discards_late_write_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let started = process.new_ref()
  let late = process.new_ref()
  let blocking = fn(_arg: OperationArg, _current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    let gate = process.new_ref()
    process.send(started, gate)
    let _ = process.receive(gate, 5000)
    process.send(late, "late-write")
    Ok(#(dynamic.string("v1"), dynamic.string("late-outcome")))
  }
  let provider =
    eff.schema("db", fn() -> eff.Effect {
      support.provide_effect([#("db", dynamic.string("v0"))])
    })
    |> eff.provides(["db"])
    |> eff.operation("db", "block", blocking)
    |> eff.build()
  let provider_id = support.insert_ok(core_handle, None, provider)
  let observer_id =
    support.insert_ok(
      core_handle,
      None,
      support.schema_done("observer", ["db"], []),
    )
  let caller =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "block", dynamic.string("x"))
    })
    |> eff.required(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller)
  let caller_id = caller_out.value
  assert support.has_call_failed_reason(caller_out.errors, caller_id, "timeout")
  let errors =
    await_crash_errors(core_handle, caller_out.errors, provider_id, 100)
  assert support.has_component_crash(errors, provider_id)
  support.assert_unknown(core_handle, provider_id, "db")
  support.assert_lookup_none(core_handle, observer_id, "db")
  support.assert_lookup_none(core_handle, caller_id, "db")
  support.settle_stable(core_handle)
  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  assert process.receive(late, 200) == Error(Nil)

  support.retire_ok(core_handle, caller_id)
  support.retire_ok(core_handle, observer_id)
  support.settle_ok(core_handle)
  let fresh_id =
    support.insert_ok(
      core_handle,
      None,
      support.provides_schema("fresh", [], [#("db", dynamic.string("fresh"))]),
    )
  support.assert_lookup_string(core_handle, fresh_id, "db", "fresh")
}

pub fn missing_required_key_call_unloads_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let caller_schema =
    eff.schema("missing-required-caller", fn() -> eff.Effect {
      call_once("required_absent", "get", dynamic.nil())
    })
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors
    == [protocol.CallProviderMissing(caller_out.value, "required_absent")]
}

pub fn required_dependency_call_error_unloads_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let provider =
    eff.schema("boom-db", fn() -> eff.Effect {
      support.provide_effect([#("boom_db", dynamic.string("v0"))])
    })
    |> eff.provides(["boom_db"])
    |> eff.operation("boom_db", "fail", boom_handler)
    |> eff.build()
  support.insert_ok(core_handle, None, provider)
  let caller_schema =
    eff.schema("boom-caller", fn() -> eff.Effect {
      call_once("boom_db", "fail", dynamic.string("x"))
    })
    |> eff.required(["boom_db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors
    == [protocol.CallFailed(caller_out.value, "boom_db", "boom")]
  support.assert_lookup_none(core_handle, caller_out.value, "boom_db")
}

fn await_crash_errors(
  handle: core.CoreHandle,
  errors: List(protocol.EnvError),
  provider_id: ComponentId,
  attempts: Int,
) -> List(protocol.EnvError) {
  case support.has_component_crash(errors, provider_id) || attempts <= 0 {
    True -> errors
    False -> {
      let delay = process.new_ref()
      let _ = process.receive(delay, 20)
      case core.settle(handle) {
        Ok(outcome) ->
          await_crash_errors(
            handle,
            list.append(errors, outcome.errors),
            provider_id,
            attempts - 1,
          )
        Error(_) -> errors
      }
    }
  }
}
