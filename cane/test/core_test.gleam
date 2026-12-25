import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/process
import gleam/dynamic
import gleam/option.{None}
import support

pub fn core_lifecycle_lookup_and_retire_test() -> Nil {
  let assert Ok(handle) = core.start()
  let provider_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("db", [], [#("db", dynamic.string("v"))]),
    )
  support.assert_lookup_string(handle, provider_id, "db", "v")

  let observer_id =
    support.insert_ok(handle, None, support.schema_done("observer", ["db"], []))
  support.assert_lookup_string(handle, observer_id, "db", "v")

  let unrelated_id =
    support.insert_ok(handle, None, support.schema_done("unrelated", [], []))
  support.assert_lookup_none(handle, unrelated_id, "db")

  support.retire_ok(handle, provider_id)
  support.assert_lookup_none(handle, observer_id, "db")
  support.assert_unknown(handle, provider_id, "db")
  support.settle_stable(handle)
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
  let caller = support.start_caller()
  process.send(
    caller,
    support.Call(fn() -> Nil {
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
  support.assert_lookup_string(handle, inserted.value, "result", "from-custom")
  support.settle_stable(handle)
}

pub fn core_abort_rollback_and_lifo_undo_test() -> Nil {
  let assert Ok(handle) = core.start()
  let aborting =
    eff.schema("aborts", fn() -> eff.Effect {
      support.provide_then_abort("k", dynamic.string("x"))
    })
    |> eff.provides(["k"])
    |> eff.build()
  let abort_id = support.insert_ok(handle, None, aborting)
  support.assert_lookup_none(handle, abort_id, "k")
  support.settle_stable(handle)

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
  let lifo_id = support.insert_ok(handle, None, lifo)
  support.assert_lookup_string(handle, lifo_id, "k", "from-custom")

  support.retire_ok(handle, lifo_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, lifo_id, "k")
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
  support.assert_lookup_none(handle, fail_id, "k")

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
  support.settle_stable(handle)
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
  support.assert_lookup_none(handle, id, "k")

  support.retire_ok(handle, id)
  support.assert_unknown(handle, id, "k")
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
  let provider_id = support.insert_ok(handle, None, provider_schema)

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
  support.insert_ok(handle, None, dependent_schema)

  support.retire_ok(handle, provider_id)
  assert process.receive(events, 1000) == Ok("dependent")
  assert process.receive(events, 1000) == Ok("provider")
  assert process.receive(events, 100) == Error(Nil)
}
