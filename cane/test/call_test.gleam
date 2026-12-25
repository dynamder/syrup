import cane/component_id.{type ComponentId}
import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/process
import cane/supervisor
import cane/symbol_table.{type OperationArg, type OperationOutcome, type Value}
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn set_handler(
  arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  case support.decode_string(arg) {
    Ok(text) -> Ok(#(dynamic.string(text), dynamic.string("set")))
    Error(_) -> Error("bad arg")
  }
}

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

fn fail_handler(
  _arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  Error("rejected")
}

fn panic_handler(
  _arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  panic as "provider-boom"
}

fn with_db_operations(
  builder: eff.SchemaBuilder,
  key: String,
) -> eff.SchemaBuilder {
  builder
  |> eff.operation(key, "set", set_handler)
  |> eff.operation(key, "same", same_handler)
  |> eff.operation(key, "fail", fail_handler)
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
  let assert Ok(provider_out) =
    core.insert(core_handle, None, provider_schema("db", "v0"))
  assert provider_out.errors == []
  let provider_id = provider_out.value
  let assert Ok(observer_out) =
    core.insert(core_handle, None, support.schema_done("obs", ["db"], []))
  assert observer_out.errors == []
  let observer_id = observer_out.value

  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_record_outcome("db", "set", dynamic.string("v1"), "seen")
    })
    |> eff.requires(["db"])
    |> eff.provides(["seen"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors == []
  let caller_id = caller_out.value

  let assert Ok(provider_lookup) = core.lookup(core_handle, provider_id, "db")
  let assert Some(provider_value) = provider_lookup.value
  assert support.decode_string(provider_value) == Ok("v1")
  let assert Ok(observer_lookup) = core.lookup(core_handle, observer_id, "db")
  let assert Some(observer_value) = observer_lookup.value
  assert support.decode_string(observer_value) == Ok("v1")
  let assert Ok(outcome_lookup) = core.lookup(core_handle, caller_id, "seen")
  let assert Some(outcome_value) = outcome_lookup.value
  assert support.decode_string(outcome_value) == Ok("set")

  let logical_schema =
    eff.schema("logical", fn() -> eff.Effect {
      call_record_outcome("db", "same", dynamic.string("x"), "log")
    })
    |> eff.requires(["db"])
    |> eff.provides(["log"])
    |> eff.build()
  let assert Ok(logical_out) = core.insert(core_handle, None, logical_schema)
  assert logical_out.errors == []
  let logical_id = logical_out.value
  let assert Ok(logical_lookup) = core.lookup(core_handle, logical_id, "db")
  let assert Some(logical_value) = logical_lookup.value
  assert support.decode_string(logical_value) == Ok("v1")
  let assert Ok(log_lookup) = core.lookup(core_handle, logical_id, "log")
  let assert Some(log_value) = log_lookup.value
  assert support.decode_string(log_value) == Ok("logical-error")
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
  let assert Ok(out) = core.insert(core_handle, None, schema)
  assert out.errors == []
  let id = out.value
  let assert Ok(found) = core.lookup(core_handle, id, "k")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("v1")
}

pub fn handler_error_unloads_caller_and_reports_error_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let assert Ok(provider_out) =
    core.insert(core_handle, None, provider_schema("db", "v0"))
  let provider_id = provider_out.value
  let caller_schema =
    eff.schema("bad", fn() -> eff.Effect {
      call_once("db", "fail", dynamic.string("x"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors
    == [
      protocol.CallFailed(caller_out.value, "db", "rejected"),
    ]
  let caller_id = caller_out.value
  let assert Ok(caller_lookup) = core.lookup(core_handle, caller_id, "db")
  assert caller_lookup.value == None
  let assert Ok(provider_lookup) = core.lookup(core_handle, provider_id, "db")
  let assert Some(provider_value) = provider_lookup.value
  assert support.decode_string(provider_value) == Ok("v0")
}

pub fn infrastructure_errors_unload_caller_and_report_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let no_handler =
    eff.schema("plain", fn() -> eff.Effect {
      support.provide_effect([#("db", dynamic.string("v0"))])
    })
    |> eff.provides(["db"])
    |> eff.build()
  let assert Ok(plain_out) = core.insert(core_handle, None, no_handler)
  assert plain_out.errors == []
  let plain_id = plain_out.value
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.requires(["db"])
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
  let assert Ok(plain_lookup) = core.lookup(core_handle, plain_id, "db")
  let assert Some(plain_value) = plain_lookup.value
  assert support.decode_string(plain_value) == Ok("v0")
}

pub fn foreign_restore_on_retire_restores_provider_value_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let assert Ok(provider_out) =
    core.insert(core_handle, None, provider_schema("db", "v0"))
  assert provider_out.errors == []
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  assert caller_out.errors == []
  let caller_id = caller_out.value
  let assert Ok(before) = core.lookup(core_handle, caller_id, "db")
  let assert Some(before_value) = before.value
  assert support.decode_string(before_value) == Ok("v1")

  let assert Ok(retired) = core.retire(core_handle, caller_id)
  assert retired.errors == []
  let assert Ok(settled) = core.settle(core_handle)
  assert settled.errors == []
  assert settled.value == protocol.Stable

  let assert Ok(observer_out) =
    core.insert(core_handle, None, support.schema_done("obs", ["db"], []))
  let assert Ok(after) = core.lookup(core_handle, observer_out.value, "db")
  let assert Some(after_value) = after.value
  assert support.decode_string(after_value) == Ok("v0")
}

pub fn provider_crash_converges_and_core_stays_usable_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let assert Ok(provider_out) =
    core.insert(core_handle, None, provider_schema("db", "v0"))
  let provider_id = provider_out.value
  let caller_schema =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "panic", dynamic.string("x"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller_schema)
  let caller_id = caller_out.value
  assert list.any(caller_out.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CallFailed(id, "db", _) -> id == caller_id
      _ -> False
    }
  })
  assert list.any(caller_out.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == provider_id
      _ -> False
    }
  })

  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(crashed))) =
    core.lookup(core_handle, provider_id, "db")
  assert crashed == provider_id
  let assert Ok(caller_lookup) = core.lookup(core_handle, caller_id, "db")
  assert caller_lookup.value == None
  let assert Ok(settled) = core.settle(core_handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let other_schema =
    eff.schema("other", fn() -> eff.Effect {
      support.provide_effect([#("other", dynamic.string("ok"))])
    })
    |> eff.provides(["other"])
    |> eff.build()
  let assert Ok(other_out) = core.insert(core_handle, None, other_schema)
  assert other_out.errors == []
  let assert Ok(other_lookup) =
    core.lookup(core_handle, other_out.value, "other")
  let assert Some(other_value) = other_lookup.value
  assert support.decode_string(other_value) == Ok("ok")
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
  assert list.any(out.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == crashed_id
      _ -> False
    }
  })
  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(removed))) =
    core.lookup(core_handle, crashed_id, "any")
  assert removed == crashed_id
  let assert Ok(settled) = core.settle(core_handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let other =
    support.provides_schema("ok", [], [#("ok", dynamic.string("yes"))])
  let assert Ok(other_out) = core.insert(core_handle, None, other)
  assert other_out.errors == []
  let assert Ok(found) = core.lookup(core_handle, other_out.value, "ok")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("yes")
}

pub fn crashed_provider_foreign_undo_reports_missing_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let assert Ok(provider_out) =
    core.insert(core_handle, None, provider_schema("db", "v0"))
  let provider_id = provider_out.value
  let holder_schema =
    eff.schema("holder", fn() -> eff.Effect {
      call_once("db", "set", dynamic.string("v1"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(holder_out) = core.insert(core_handle, None, holder_schema)
  assert holder_out.errors == []
  let holder_id = holder_out.value
  let trigger_schema =
    eff.schema("trigger", fn() -> eff.Effect {
      call_once("db", "panic", dynamic.string("x"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(trigger_out) = core.insert(core_handle, None, trigger_schema)
  let trigger_id = trigger_out.value
  let assert Ok(settled) = core.settle(core_handle)
  let errors = list.append(trigger_out.errors, settled.errors)
  assert list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == provider_id
      _ -> False
    }
  })
  assert list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CallFailed(id, "db", _) -> id == trigger_id
      _ -> False
    }
  })
  assert list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.UndoProviderMissing(provider, "db") -> provider == provider_id
      _ -> False
    }
  })
  let assert Ok(holder_lookup) = core.lookup(core_handle, holder_id, "db")
  assert holder_lookup.value == None
}

pub fn graceful_retire_reports_no_crash_test() -> Nil {
  let assert Ok(supervised) = supervisor.start()
  let core_handle = supervised.core
  let provider = support.provides_schema("p", [], [#("k", dynamic.string("v"))])
  let assert Ok(provider_out) = core.insert(core_handle, None, provider)
  assert provider_out.errors == []
  let dependent = support.schema_done("dep", ["k"], [])
  let assert Ok(dependent_out) = core.insert(core_handle, None, dependent)
  assert dependent_out.errors == []

  let assert Ok(retired_dep) = core.retire(core_handle, dependent_out.value)
  assert retired_dep.errors == []
  let assert Ok(retired_provider) = core.retire(core_handle, provider_out.value)
  assert retired_provider.errors == []
  let assert Ok(settled) = core.settle(core_handle)
  assert settled.errors == []
  assert settled.value == protocol.Stable
  let assert Ok(settled_again) = core.settle(core_handle)
  assert settled_again.errors == []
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
  let assert Ok(provider_out) = core.insert(core_handle, None, provider)
  assert provider_out.errors == []
  let provider_id = provider_out.value
  let observer = support.schema_done("observer", ["db"], [])
  let assert Ok(observer_out) = core.insert(core_handle, None, observer)
  assert observer_out.errors == []
  let observer_id = observer_out.value
  let caller =
    eff.schema("caller", fn() -> eff.Effect {
      call_once("db", "block", dynamic.string("x"))
    })
    |> eff.requires(["db"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(core_handle, None, caller)
  let caller_id = caller_out.value
  assert list.any(caller_out.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CallFailed(id, "db", reason) ->
        id == caller_id && reason == "timeout"
      _ -> False
    }
  })
  let errors =
    await_crash_errors(core_handle, caller_out.errors, provider_id, 100)
  assert list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == provider_id
      _ -> False
    }
  })
  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(removed))) =
    core.lookup(core_handle, provider_id, "db")
  assert removed == provider_id
  let assert Ok(observer_lookup) = core.lookup(core_handle, observer_id, "db")
  assert observer_lookup.value == None
  let assert Ok(caller_lookup) = core.lookup(core_handle, caller_id, "db")
  assert caller_lookup.value == None
  let assert Ok(settled) = core.settle(core_handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []
  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  assert process.receive(late, 200) == Error(Nil)

  let assert Ok(retired_caller) = core.retire(core_handle, caller_id)
  assert retired_caller.errors == []
  let assert Ok(retired_observer) = core.retire(core_handle, observer_id)
  assert retired_observer.errors == []
  let assert Ok(cleaned) = core.settle(core_handle)
  assert cleaned.errors == []
  let fresh =
    support.provides_schema("fresh", [], [#("db", dynamic.string("fresh"))])
  let assert Ok(fresh_out) = core.insert(core_handle, None, fresh)
  assert fresh_out.errors == []
  let assert Ok(found) = core.lookup(core_handle, fresh_out.value, "db")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("fresh")
}

fn has_component_crash(
  errors: List(protocol.EnvError),
  id: ComponentId,
) -> Bool {
  list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(crashed, _) -> crashed == id
      _ -> False
    }
  })
}

fn await_crash_errors(
  handle: core.CoreHandle,
  errors: List(protocol.EnvError),
  provider_id: ComponentId,
  attempts: Int,
) -> List(protocol.EnvError) {
  case has_component_crash(errors, provider_id) || attempts <= 0 {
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
