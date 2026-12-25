import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import cane/supervisor
import cane/symbol_table.{type Value}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import support

fn instantiate_then_provide(
  tag: String,
  child: eff.ComponentSchema,
  report: process.ActorRef(#(String, eff.ComponentId)),
  key: String,
  value: Dynamic,
) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #(tag, child_id))
          #(eff.Next(eff.Provide(key, value)), support.done())
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Next(eff.Instantiate(child)), after)
  })
}

fn collect_ids(
  report: process.ActorRef(#(String, eff.ComponentId)),
) -> #(eff.ComponentId, eff.ComponentId) {
  let first = receive_report(report)
  let second = receive_report(report)
  case first.0, second.0 {
    "child", "grand" -> #(first.1, second.1)
    "grand", "child" -> #(second.1, first.1)
    _, _ -> panic as "unexpected report tags"
  }
}

fn receive_report(
  report: process.ActorRef(#(String, eff.ComponentId)),
) -> #(String, eff.ComponentId) {
  let assert Ok(pair) = process.receive(report, 3000)
  pair
}

fn insert_tree(
  handle: core.CoreHandle,
  report: process.ActorRef(#(String, eff.ComponentId)),
) -> #(eff.ComponentId, eff.ComponentId, eff.ComponentId) {
  let grand =
    support.provides_schema("grand", [], [#("grand", dynamic.string("g"))])
  let child =
    eff.schema("child", fn() -> eff.Effect {
      instantiate_then_provide(
        "grand",
        grand,
        report,
        "child",
        dynamic.string("c"),
      )
    })
    |> eff.provides(["child"])
    |> eff.build()
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      instantiate_then_provide(
        "child",
        child,
        report,
        "parent",
        dynamic.string("p"),
      )
    })
    |> eff.provides(["parent"])
    |> eff.build()
  let assert Ok(out) = core.insert(handle, None, parent)
  assert out.errors == []
  let parent_id = out.value
  let #(child_id, grand_id) = collect_ids(report)
  assert eff.component_id_to_int(parent_id) < eff.component_id_to_int(child_id)
  assert eff.component_id_to_int(child_id) < eff.component_id_to_int(grand_id)
  #(parent_id, child_id, grand_id)
}

fn assert_string_lookup(
  handle: core.CoreHandle,
  caller: eff.ComponentId,
  key: String,
  expected: String,
) -> Nil {
  let assert Ok(outcome) = core.lookup(handle, caller, key)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  assert support.decode_string(value) == Ok(expected)
}

fn assert_unknown(
  handle: core.CoreHandle,
  caller: eff.ComponentId,
  key: String,
) -> Nil {
  let assert Error(error) = core.lookup(handle, caller, key)
  assert error == protocol.CoreEnvError(protocol.UnknownComponent(caller))
}

type CallerMessage {
  Run(run: fn() -> Nil)
}

fn caller_handler(
  state: Nil,
  message: CallerMessage,
) -> actor.Next(Nil, CallerMessage) {
  case message {
    Run(run) -> {
      run()
      actor.continue(state)
    }
  }
}

fn start_caller() -> process.ActorRef(CallerMessage) {
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_: process.ActorRef(CallerMessage)) -> Nil { Nil },
      caller_handler,
      None,
    )
  started.data
}

fn blocking_run(
  gate_report: process.ActorRef(process.ActorRef(Nil)),
) -> eff.Custom {
  fn() -> Dynamic {
    let gate = process.new_ref()
    process.send(gate_report, gate)
    let _ = process.receive(gate, 5000)
    dynamic.nil()
  }
}

fn child_provider_schema(
  report: process.ActorRef(#(String, eff.ComponentId)),
) -> eff.ComponentSchema {
  let grand =
    support.provides_schema("grand", [], [#("grand", dynamic.string("g"))])
  eff.schema("child", fn() -> eff.Effect {
    instantiate_then_provide(
      "grand",
      grand,
      report,
      "child",
      dynamic.string("c"),
    )
  })
  |> eff.provides(["child"])
  |> eff.build()
}

fn parent_gate_effect(
  child: eff.ComponentSchema,
  report: process.ActorRef(#(String, eff.ComponentId)),
  gate_report: process.ActorRef(process.ActorRef(Nil)),
) -> eff.Effect {
  let after_custom =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Abort, support.done())
    })
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #("child", child_id))
          #(eff.Next(eff.RunCustom(blocking_run(gate_report))), after_custom)
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Next(eff.Instantiate(child)), after)
  })
}

fn parent_panic_effect(
  child: eff.ComponentSchema,
  report: process.ActorRef(#(String, eff.ComponentId)),
  gate_report: process.ActorRef(process.ActorRef(Nil)),
) -> eff.Effect {
  let after_custom =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      panic as "parent-boom"
    })
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #("child", child_id))
          #(eff.Next(eff.RunCustom(blocking_run(gate_report))), after_custom)
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Next(eff.Instantiate(child)), after)
  })
}

fn started_async(
  core_handle: core.CoreHandle,
  schema: eff.ComponentSchema,
  done: process.ActorRef(
    Result(protocol.Outcome(eff.ComponentId), protocol.CoreError),
  ),
) -> Nil {
  let caller = start_caller()
  let run = fn() -> Nil {
    let result = core.insert(core_handle, None, schema)
    process.send(done, result)
  }
  process.send(caller, Run(run))
}

type WatchMessage {
  Watch(pid: process.Pid)
  Down(reason: String)
}

fn watch_handler(
  state: process.ActorRef(String),
  message: WatchMessage,
) -> actor.Next(process.ActorRef(String), WatchMessage) {
  case message {
    Watch(pid) -> {
      process.monitor(pid)
      process.send(state, "watching")
      actor.continue(state)
    }
    Down(_reason) -> {
      process.send(state, "stopped")
      actor.continue(state)
    }
  }
}

pub fn instantiate_builds_tree_and_lookup_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)
  assert_string_lookup(handle, parent_id, "parent", "p")
  assert_string_lookup(handle, child_id, "child", "c")
  assert_string_lookup(handle, grand_id, "grand", "g")

  let observer =
    support.schema_done("observer", ["parent", "child", "grand"], [])
  let assert Ok(obs_out) = core.insert(handle, None, observer)
  assert obs_out.errors == []
  let observer_id = obs_out.value
  assert_string_lookup(handle, observer_id, "parent", "p")
  assert_string_lookup(handle, observer_id, "child", "c")
  assert_string_lookup(handle, observer_id, "grand", "g")
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let assert Ok(obs_retired) = core.retire(handle, observer_id)
  assert obs_retired.errors == []
  let assert Ok(parent_retired) = core.retire(handle, parent_id)
  assert parent_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
}

pub fn retire_child_then_parent_cleanup_is_idempotent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)

  let assert Ok(child_retired) = core.retire(handle, child_id)
  assert child_retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
  assert_string_lookup(handle, parent_id, "parent", "p")

  let assert Ok(parent_retired) = core.retire(handle, parent_id)
  assert parent_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
  assert_unknown(handle, parent_id, "parent")
}

pub fn retire_parent_tears_down_full_subtree_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)

  let assert Ok(retired) = core.retire(handle, parent_id)
  assert retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []
  assert_unknown(handle, parent_id, "parent")
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
}

pub fn parent_abort_retires_subtree_and_dependent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let events = process.new_ref()
  let report = process.new_ref()
  let gate_report = process.new_ref()
  let observer =
    eff.schema("observer", fn() -> eff.Effect {
      support.custom_then_done_effect(fn() -> Dynamic {
        process.send(events, "observer-started")
        dynamic.nil()
      })
    })
    |> eff.requires(["child", "grand"])
    |> eff.build()
  let assert Ok(obs_out) = core.insert(handle, None, observer)
  assert obs_out.errors == []
  let observer_id = obs_out.value

  let child = child_provider_schema(report)
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      parent_gate_effect(child, report, gate_report)
    })
    |> eff.build()
  let done = process.new_ref()
  started_async(handle, parent, done)

  let #(child_id, grand_id) = collect_ids(report)
  assert process.receive(events, 5000) == Ok("observer-started")
  let assert Ok(gate) = process.receive(gate_report, 3000)
  process.send(gate, Nil)

  let assert Ok(result) = process.receive(done, 5000)
  let assert Ok(outcome) = result
  assert outcome.errors == []
  let parent_id = outcome.value
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
  let assert Ok(observer_lookup) = core.lookup(handle, observer_id, "child")
  assert observer_lookup.value == None
  assert observer_lookup.errors == []
  let assert Ok(parent_lookup) = core.lookup(handle, parent_id, "parent")
  assert parent_lookup.value == None
  assert parent_lookup.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let assert Ok(parent_retired) = core.retire(handle, parent_id)
  assert parent_retired.errors == []
  let assert Ok(obs_retired) = core.retire(handle, observer_id)
  assert obs_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
}

pub fn parent_crash_cleans_subtree_and_dependents_test() -> Nil {
  let assert Ok(handle) = core.start()
  let events = process.new_ref()
  let report = process.new_ref()
  let gate_report = process.new_ref()
  let observer =
    eff.schema("observer", fn() -> eff.Effect {
      support.custom_then_done_effect(fn() -> Dynamic {
        eff.register_undo(fn() -> Nil {
          process.send(events, "observer-undone")
        })
        process.send(events, "observer-started")
        dynamic.nil()
      })
    })
    |> eff.requires(["child", "grand"])
    |> eff.build()
  let assert Ok(obs_out) = core.insert(handle, None, observer)
  assert obs_out.errors == []
  let observer_id = obs_out.value

  let child = child_provider_schema(report)
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      parent_panic_effect(child, report, gate_report)
    })
    |> eff.build()
  let done = process.new_ref()
  started_async(handle, parent, done)

  let #(child_id, grand_id) = collect_ids(report)
  assert process.receive(events, 5000) == Ok("observer-started")
  let assert Ok(gate) = process.receive(gate_report, 3000)
  process.send(gate, Nil)

  let assert Ok(result) = process.receive(done, 5000)
  let assert Ok(outcome) = result
  let parent_id = outcome.value
  assert list.any(outcome.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == parent_id
      _ -> False
    }
  })
  assert !list.any(outcome.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == observer_id
      _ -> False
    }
  })
  assert process.receive(events, 3000) == Ok("observer-undone")
  assert_unknown(handle, parent_id, "parent")
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
  let assert Ok(observer_lookup) = core.lookup(handle, observer_id, "child")
  assert observer_lookup.value == None
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let fresh =
    support.provides_schema("fresh", [], [#("fresh", dynamic.string("ok"))])
  let assert Ok(fresh_out) = core.insert(handle, None, fresh)
  assert fresh_out.errors == []
  assert_string_lookup(handle, fresh_out.value, "fresh", "ok")
  let assert Ok(obs_retired) = core.retire(handle, observer_id)
  assert obs_retired.errors == []
  let assert Ok(fresh_retired) = core.retire(handle, fresh_out.value)
  assert fresh_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
}

pub fn child_crash_propagates_to_parent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let child_gate = process.new_ref()
  let child_run = fn() -> Dynamic {
    let gate = process.new_ref()
    process.send(child_gate, gate)
    let _ = process.receive(gate, 5000)
    dynamic.nil()
  }
  let child_after =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      panic as "child-boom"
    })
  let child =
    eff.schema("child", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Next(eff.RunCustom(child_run)), child_after)
      })
    })
    |> eff.build()
  let parent_after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #("child", child_id))
          #(eff.Done, support.done())
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Next(eff.Instantiate(child)), parent_after)
      })
    })
    |> eff.build()
  let done = process.new_ref()
  started_async(handle, parent, done)

  let child_id = collect_ids_single(report)
  let assert Ok(gate) = process.receive(child_gate, 5000)
  process.send(gate, Nil)

  let assert Ok(result) = process.receive(done, 5000)
  let assert Ok(outcome) = result
  let parent_id = outcome.value
  assert list.any(outcome.errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == child_id
      _ -> False
    }
  })
  let poll_errors = await_removed(handle, parent_id, "parent")
  let assert Ok(settled) = core.settle(handle)
  let errors =
    list.append(list.append(outcome.errors, poll_errors), settled.errors)
  assert list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.ComponentCrashed(id, _) -> id == parent_id
      _ -> False
    }
  })
  assert settled.value == protocol.Stable
  assert_unknown(handle, parent_id, "parent")
  assert_unknown(handle, child_id, "child")

  let fresh =
    support.provides_schema("fresh", [], [#("fresh", dynamic.string("ok"))])
  let assert Ok(fresh_out) = core.insert(handle, None, fresh)
  assert fresh_out.errors == []
  assert_string_lookup(handle, fresh_out.value, "fresh", "ok")
}

fn await_removed(
  handle: core.CoreHandle,
  caller: eff.ComponentId,
  key: String,
) -> List(protocol.EnvError) {
  let delay = process.new_ref()
  await_removed_loop(handle, caller, key, delay, 100, [])
}

fn await_removed_loop(
  handle: core.CoreHandle,
  caller: eff.ComponentId,
  key: String,
  delay: process.ActorRef(Nil),
  attempts: Int,
  errors: List(protocol.EnvError),
) -> List(protocol.EnvError) {
  case attempts <= 0 {
    True -> errors
    False ->
      case core.lookup(handle, caller, key) {
        Error(_) -> errors
        Ok(outcome) -> {
          let _ = process.receive(delay, 20)
          await_removed_loop(
            handle,
            caller,
            key,
            delay,
            attempts - 1,
            list.append(errors, outcome.errors),
          )
        }
      }
  }
}

fn collect_ids_single(
  report: process.ActorRef(#(String, eff.ComponentId)),
) -> eff.ComponentId {
  let pair = receive_report(report)
  assert pair.0 == "child"
  pair.1
}

fn leaf_provider(key: String, value: String) -> eff.ComponentSchema {
  support.provides_schema("leaf", [], [#(key, dynamic.string(value))])
}

pub fn replace_preserves_parent_and_retires_with_parent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      instantiate_then_provide(
        "child",
        leaf_provider("childkey", "c1"),
        report,
        "parentkey",
        dynamic.string("p"),
      )
    })
    |> eff.provides(["parentkey"])
    |> eff.build()
  let assert Ok(parent_out) = core.insert(handle, None, parent)
  assert parent_out.errors == []
  let parent_id = parent_out.value
  let child_id = collect_ids_single(report)
  assert_string_lookup(handle, child_id, "childkey", "c1")

  let assert Ok(replaced) =
    core.replace(handle, child_id, leaf_provider("childkey", "c2"))
  assert replaced.errors == []
  let replacement_id = replaced.value
  assert replacement_id != child_id
  assert_string_lookup(handle, replacement_id, "childkey", "c2")
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []

  let assert Ok(parent_retired) = core.retire(handle, parent_id)
  assert parent_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
  assert_unknown(handle, parent_id, "parentkey")
  assert_unknown(handle, replacement_id, "childkey")
}

pub fn supervisor_stop_terminates_components_test() -> Nil {
  let assert Ok(supervised) = supervisor.start()
  let observed = process.new_ref()
  let capture = fn(_arg: Dynamic, current: Option(Value)) -> Result(
    #(Value, Value),
    String,
  ) {
    let owned = process.new_ref()
    process.send(observed, process.subject_pid(owned))
    let value = case current {
      Some(existing) -> existing
      None -> dynamic.string("")
    }
    Ok(#(value, dynamic.string("captured")))
  }
  let provider =
    eff.schema("provider", fn() -> eff.Effect {
      support.provide_effect([#("k", dynamic.string("v"))])
    })
    |> eff.provides(["k"])
    |> eff.operation("k", "capture", capture)
    |> eff.build()
  let assert Ok(provider_out) = core.insert(supervised.core, None, provider)
  assert provider_out.errors == []
  let caller =
    eff.schema("caller", fn() -> eff.Effect {
      support.once(eff.Call(key: "k", op: "capture", arg: dynamic.nil()))
    })
    |> eff.requires(["k"])
    |> eff.build()
  let assert Ok(caller_out) = core.insert(supervised.core, None, caller)
  assert caller_out.errors == []
  let assert Ok(provider_pid) = process.receive(observed, 3000)

  let watched = process.new_ref()
  let assert Ok(watcher) =
    rt.start_with_down_handler(
      fn(_: process.ActorRef(WatchMessage)) -> Result(
        process.ActorRef(String),
        String,
      ) {
        Ok(watched)
      },
      watch_handler,
      fn(_: process.Pid, _: process.MonitorRef, _: String) -> WatchMessage {
        Down("down")
      },
    )
  process.send(watcher, Watch(provider_pid))
  assert process.receive(watched, 3000) == Ok("watching")

  supervisor.stop(supervised)
  assert process.receive(watched, 3000) == Ok("stopped")
}

pub fn inserted_child_under_parent_removed_on_parent_retire_test() -> Nil {
  let assert Ok(handle) = core.start()
  let parent =
    support.provides_schema("parent", [], [#("parent", dynamic.string("p"))])
  let assert Ok(parent_out) = core.insert(handle, None, parent)
  assert parent_out.errors == []
  let parent_id = parent_out.value
  let child =
    support.provides_schema("child", [], [#("child", dynamic.string("c"))])
  let assert Ok(child_out) = core.insert(handle, Some(parent_id), child)
  assert child_out.errors == []
  let child_id = child_out.value
  let grand =
    support.provides_schema("grand", [], [#("grand", dynamic.string("g"))])
  let assert Ok(grand_out) = core.insert(handle, Some(child_id), grand)
  assert grand_out.errors == []
  let grand_id = grand_out.value
  let unrelated =
    support.provides_schema("unrelated", [], [#("u", dynamic.string("u"))])
  let assert Ok(other_out) = core.insert(handle, None, unrelated)
  assert other_out.errors == []
  let other_id = other_out.value
  assert_string_lookup(handle, child_id, "child", "c")
  assert_string_lookup(handle, grand_id, "grand", "g")

  let assert Ok(retired) = core.retire(handle, parent_id)
  assert retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []
  assert_unknown(handle, parent_id, "parent")
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
  assert_string_lookup(handle, other_id, "u", "u")

  let assert Ok(other_retired) = core.retire(handle, other_id)
  assert other_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
}

pub fn parent_view_change_unload_retires_attached_descendants_test() -> Nil {
  let assert Ok(handle) = core.start()
  let dep = support.provides_schema("dep", [], [#("dep", dynamic.string("d"))])
  let assert Ok(dep_out) = core.insert(handle, None, dep)
  assert dep_out.errors == []
  let dep_id = dep_out.value
  let parent =
    support.provides_schema("parent", ["dep"], [
      #("parentkey", dynamic.string("p")),
    ])
  let assert Ok(parent_out) = core.insert(handle, None, parent)
  assert parent_out.errors == []
  let parent_id = parent_out.value
  let child =
    support.provides_schema("child", [], [#("child", dynamic.string("c"))])
  let assert Ok(child_out) = core.insert(handle, Some(parent_id), child)
  assert child_out.errors == []
  let child_id = child_out.value
  let grand =
    support.provides_schema("grand", [], [#("grand", dynamic.string("g"))])
  let assert Ok(grand_out) = core.insert(handle, Some(child_id), grand)
  assert grand_out.errors == []
  let grand_id = grand_out.value
  let unrelated =
    support.provides_schema("unrelated", [], [
      #("unrelated", dynamic.string("u")),
    ])
  let assert Ok(unrelated_out) = core.insert(handle, None, unrelated)
  assert unrelated_out.errors == []
  let unrelated_id = unrelated_out.value

  assert_string_lookup(handle, parent_id, "parentkey", "p")
  assert_string_lookup(handle, child_id, "child", "c")
  assert_string_lookup(handle, grand_id, "grand", "g")

  let assert Ok(dep_retired) = core.retire(handle, dep_id)
  assert dep_retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == protocol.Stable
  assert settled.errors == []
  assert_unknown(handle, dep_id, "dep")
  assert_unknown(handle, child_id, "child")
  assert_unknown(handle, grand_id, "grand")
  let assert Ok(parent_lookup) = core.lookup(handle, parent_id, "parentkey")
  assert parent_lookup.value == None
  assert parent_lookup.errors == []
  assert_string_lookup(handle, unrelated_id, "unrelated", "u")

  let assert Ok(parent_retired) = core.retire(handle, parent_id)
  assert parent_retired.errors == []
  let assert Ok(unrelated_retired) = core.retire(handle, unrelated_id)
  assert unrelated_retired.errors == []
  let assert Ok(cleaned) = core.settle(handle)
  assert cleaned.value == protocol.Stable
  assert cleaned.errors == []
}
