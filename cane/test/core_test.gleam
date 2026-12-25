import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import gleam/dynamic
import gleam/option.{None, Some}
import gleam/otp/actor
import support

type CallerMessage {
  Call(run: fn() -> Nil)
}

fn idle_caller(
  state: Nil,
  message: CallerMessage,
) -> actor.Next(Nil, CallerMessage) {
  case message {
    Call(run) -> {
      run()
      actor.continue(state)
    }
  }
}

pub fn core_lifecycle_lookup_and_retire_test() -> Nil {
  let assert Ok(handle) = core.start()
  let provider_schema =
    support.provides_schema("db", [], [#("db", dynamic.string("v"))])
  let assert Ok(prov_out) = core.insert(handle, None, provider_schema)
  assert prov_out.errors == []
  let provider_id = prov_out.value
  let assert Ok(own) = core.lookup(handle, provider_id, "db")
  let assert Some(own_value) = own.value
  assert support.decode_string(own_value) == Ok("v")

  let observer_schema = support.schema_done("observer", ["db"], [])
  let assert Ok(obs_out) = core.insert(handle, None, observer_schema)
  assert obs_out.errors == []
  let observer_id = obs_out.value
  let assert Ok(seen) = core.lookup(handle, observer_id, "db")
  let assert Some(seen_value) = seen.value
  assert support.decode_string(seen_value) == Ok("v")

  let unrelated_schema = support.schema_done("unrelated", [], [])
  let assert Ok(unrel_out) = core.insert(handle, None, unrelated_schema)
  assert unrel_out.errors == []
  let unrelated_id = unrel_out.value
  let assert Ok(hidden) = core.lookup(handle, unrelated_id, "db")
  assert hidden.value == None

  let assert Ok(retired) = core.retire(handle, provider_id)
  assert retired.errors == []
  let assert Ok(after_lookup) = core.lookup(handle, observer_id, "db")
  assert after_lookup.value == None
  let assert Error(error) = core.lookup(handle, provider_id, "db")
  assert error == protocol.CoreEnvError(protocol.UnknownComponent(provider_id))
  let assert Ok(settled) = core.settle(handle)
  assert settled.errors == []
  assert settled.value == protocol.Stable
}

pub fn core_custom_worker_is_async_and_replies_after_stable_test() -> Nil {
  let assert Ok(handle) = core.start()
  let started = process.new_ref()
  let run = fn() -> dynamic.Dynamic {
    let gate = process.new_ref()
    process.send(started, gate)
    let _ = process.receive(gate, 5000)
    dynamic.string("from-custom")
  }
  let schema =
    eff.schema("custom", fn() -> eff.Effect {
      support.custom_then_provide_effect(
        run,
        "result",
        fn(value: dynamic.Dynamic) -> dynamic.Dynamic { value },
      )
    })
    |> eff.provides(["result"])
    |> eff.build()
  let done = process.new_ref()
  let core_handle = handle
  let assert Ok(caller_started) =
    rt.start_and_link_to(
      fn(_: process.ActorRef(CallerMessage)) -> Nil { Nil },
      idle_caller,
      None,
    )
  let caller = caller_started.data
  process.send(
    caller,
    Call(fn() -> Nil {
      let result = core.insert(core_handle, None, schema)
      process.send(done, result)
      Nil
    }),
  )

  let assert Ok(gate) = process.receive(started, 5000)
  assert process.receive(done, 100) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(inserted_result) = process.receive(done, 5000)
  let assert Ok(inserted) = inserted_result
  assert inserted.errors == []
  let id = inserted.value
  let assert Ok(found) = core.lookup(handle, id, "result")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("from-custom")
  let assert Ok(settled) = core.settle(handle)
  assert settled.errors == []
  assert settled.value == protocol.Stable
}

pub fn core_abort_rollback_and_lifo_undo_test() -> Nil {
  let assert Ok(handle) = core.start()
  let aborting =
    eff.schema("aborts", fn() -> eff.Effect {
      support.provide_then_abort("k", dynamic.string("x"))
    })
    |> eff.provides(["k"])
    |> eff.build()
  let assert Ok(abort_out) = core.insert(handle, None, aborting)
  assert abort_out.errors == []
  let abort_id = abort_out.value
  let assert Ok(rolled_back) = core.lookup(handle, abort_id, "k")
  assert rolled_back.value == None
  let assert Ok(settled_abort) = core.settle(handle)
  assert settled_abort.errors == []
  assert settled_abort.value == protocol.Stable

  let events = process.new_ref()
  let run = fn() -> dynamic.Dynamic {
    eff.register_undo(fn() -> Nil { process.send(events, "first") })
    eff.register_undo(fn() -> Nil { process.send(events, "second") })
    dynamic.string("from-custom")
  }
  let lifo =
    eff.schema("lifo", fn() -> eff.Effect {
      support.custom_then_provide_effect(
        run,
        "k",
        fn(value: dynamic.Dynamic) -> dynamic.Dynamic { value },
      )
    })
    |> eff.provides(["k"])
    |> eff.build()
  let assert Ok(lifo_out) = core.insert(handle, None, lifo)
  assert lifo_out.errors == []
  let lifo_id = lifo_out.value
  let assert Ok(found) = core.lookup(handle, lifo_id, "k")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("from-custom")

  let assert Ok(retired) = core.retire(handle, lifo_id)
  assert retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  let assert Error(error) = core.lookup(handle, lifo_id, "k")
  assert error == protocol.CoreEnvError(protocol.UnknownComponent(lifo_id))
  assert process.receive(events, 1000) == Ok("second")
  assert process.receive(events, 1000) == Ok("first")
}

pub fn core_custom_failure_and_unsupported_actions_test() -> Nil {
  let assert Ok(handle) = core.start()
  let failing = fn() -> dynamic.Dynamic { panic as "boom" }
  let failing_schema =
    eff.schema("fails", fn() -> eff.Effect {
      support.custom_then_provide_effect(
        failing,
        "k",
        fn(value: dynamic.Dynamic) -> dynamic.Dynamic { value },
      )
    })
    |> eff.provides(["k"])
    |> eff.build()
  let assert Ok(fail_out) = core.insert(handle, None, failing_schema)
  let assert [protocol.CustomFailed(fail_id, _)] = fail_out.errors
  assert fail_id == fail_out.value
  let assert Ok(failed_lookup) = core.lookup(handle, fail_id, "k")
  assert failed_lookup.value == None

  let call_schema =
    eff.schema("ops", fn() -> eff.Effect { support.call_effect("db") })
    |> eff.build()
  let assert Ok(op_out) = core.insert(handle, None, call_schema)
  assert op_out.errors == [protocol.CallProviderMissing(op_out.value, "db")]

  let undeclared_schema =
    eff.schema("bad-provide", fn() -> eff.Effect {
      support.once(eff.Provide("k", dynamic.string("x")))
    })
    |> eff.build()
  let assert Ok(bad_out) = core.insert(handle, None, undeclared_schema)
  assert bad_out.errors == [protocol.UndeclaredProvide(bad_out.value, "k")]
  let assert Ok(settled) = core.settle(handle)
  assert settled.errors == []
  assert settled.value == protocol.Stable
}

pub fn custom_failure_runs_registered_undo_test() -> Nil {
  let assert Ok(handle) = core.start()
  let compensated = process.new_ref()
  let failing = fn() -> dynamic.Dynamic {
    eff.register_undo(fn() -> Nil { process.send(compensated, "undone") })
    panic as "boom"
  }
  let schema =
    eff.schema("failing-custom", fn() -> eff.Effect {
      support.custom_then_provide_effect(
        failing,
        "k",
        fn(value: dynamic.Dynamic) -> dynamic.Dynamic { value },
      )
    })
    |> eff.provides(["k"])
    |> eff.build()
  let assert Ok(outcome) = core.insert(handle, None, schema)
  let id = outcome.value
  let assert [protocol.CustomFailed(failed_id, _)] = outcome.errors
  assert failed_id == id
  assert process.receive(compensated, 1000) == Ok("undone")
  let assert Ok(found) = core.lookup(handle, id, "k")
  assert found.value == None

  let assert Ok(retired) = core.retire(handle, id)
  assert retired.errors == []
  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(removed))) =
    core.lookup(handle, id, "k")
  assert removed == id
}

pub fn provider_undo_runs_after_dependents_inactive_test() -> Nil {
  let assert Ok(handle) = core.start()
  let events = process.new_ref()
  let provider_run = fn() -> dynamic.Dynamic {
    eff.register_undo(fn() -> Nil { process.send(events, "provider") })
    dynamic.string("started")
  }
  let provider_schema =
    eff.schema("provider", fn() -> eff.Effect {
      support.custom_then_provide_effect(
        provider_run,
        "dep",
        fn(_: dynamic.Dynamic) -> dynamic.Dynamic { dynamic.string("value") },
      )
    })
    |> eff.provides(["dep"])
    |> eff.build()
  let assert Ok(provider_out) = core.insert(handle, None, provider_schema)
  assert provider_out.errors == []
  let provider_id = provider_out.value

  let dependent_run = fn() -> dynamic.Dynamic {
    eff.register_undo(fn() -> Nil { process.send(events, "dependent") })
    dynamic.string("done")
  }
  let dependent_schema =
    eff.schema("dependent", fn() -> eff.Effect {
      support.custom_then_done_effect(dependent_run)
    })
    |> eff.requires(["dep"])
    |> eff.build()
  let assert Ok(dependent_out) = core.insert(handle, None, dependent_schema)
  assert dependent_out.errors == []

  let assert Ok(retired) = core.retire(handle, provider_id)
  assert retired.errors == []
  assert process.receive(events, 1000) == Ok("dependent")
  assert process.receive(events, 1000) == Ok("provider")
  assert process.receive(events, 100) == Error(Nil)
}

pub fn lookup_after_provider_withdrawal_returns_none_test() -> Nil {
  let assert Ok(handle) = core.start()
  let provider_schema =
    support.provides_schema("db", [], [#("db", dynamic.string("v"))])
  let assert Ok(provider_out) = core.insert(handle, None, provider_schema)
  let provider_id = provider_out.value
  let observer_schema = support.schema_done("observer", ["db"], [])
  let assert Ok(observer_out) = core.insert(handle, None, observer_schema)
  let observer_id = observer_out.value
  let assert Ok(before) = core.lookup(handle, observer_id, "db")
  assert before.value != None

  let assert Ok(retired) = core.retire(handle, provider_id)
  assert retired.errors == []
  let assert Ok(after) = core.lookup(handle, observer_id, "db")
  assert after.value == None
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
}
