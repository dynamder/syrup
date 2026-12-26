import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{
  type OperationArg, type OperationOutcome, type Value,
}
import cane/core
import cane/effect as eff
import cane/protocol
import cane/runtime/process
import cane/supervisor
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn instantiate_then_provide(
  tag: String,
  child: eff.ComponentSchema,
  report: process.ActorRef(#(String, ComponentId)),
  key: String,
  value: Dynamic,
) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #(tag, child_id))
          #(eff.Provide(key, value), support.done())
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Instantiate(child), after)
  })
}

fn collect_ids(
  report: process.ActorRef(#(String, ComponentId)),
) -> #(ComponentId, ComponentId) {
  let first = receive_report(report)
  let second = receive_report(report)
  case first.0, second.0 {
    "child", "grand" -> #(first.1, second.1)
    "grand", "child" -> #(second.1, first.1)
    _, _ -> panic as "unexpected report tags"
  }
}

fn receive_report(
  report: process.ActorRef(#(String, ComponentId)),
) -> #(String, ComponentId) {
  let assert Ok(pair) = process.receive(report, 3000)
  pair
}

fn collect_ids_single(
  report: process.ActorRef(#(String, ComponentId)),
) -> ComponentId {
  let pair = receive_report(report)
  assert pair.0 == "child"
  pair.1
}

fn insert_tree(
  handle: core.CoreHandle,
  report: process.ActorRef(#(String, ComponentId)),
) -> #(ComponentId, ComponentId, ComponentId) {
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
  let parent_id = support.insert_ok(handle, None, parent)
  let #(child_id, grand_id) = collect_ids(report)
  assert parent_id != child_id
  assert child_id != grand_id
  #(parent_id, child_id, grand_id)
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
  report: process.ActorRef(#(String, ComponentId)),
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

fn parent_gated_effect(
  child: eff.ComponentSchema,
  report: process.ActorRef(#(String, ComponentId)),
  gate_report: process.ActorRef(process.ActorRef(Nil)),
  after_custom: eff.Effect,
) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(child_id) -> {
          process.send(report, #("child", child_id))
          #(eff.RunCustom(blocking_run(gate_report)), after_custom)
        }
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Instantiate(child), after)
  })
}

fn started_async(
  core_handle: core.CoreHandle,
  schema: eff.ComponentSchema,
  done: process.ActorRef(
    Result(protocol.Outcome(ComponentId), protocol.CoreError),
  ),
) -> Nil {
  let caller = support.start_caller()
  let run = fn() -> Nil {
    let result = core.insert(core_handle, None, schema)
    process.send(done, result)
  }
  process.send(caller, support.Call(run))
}

fn insert_provider(
  handle: core.CoreHandle,
  parent: Option(ComponentId),
  name: String,
  key: String,
  value: String,
) -> ComponentId {
  support.insert_ok(
    handle,
    parent,
    support.provides_schema(name, [], [#(key, dynamic.string(value))]),
  )
}

pub fn instantiate_builds_tree_and_lookup_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)
  support.assert_lookup_string(handle, parent_id, "parent", "p")
  support.assert_lookup_string(handle, child_id, "child", "c")
  support.assert_lookup_string(handle, grand_id, "grand", "g")

  let observer_id =
    support.insert_ok(
      handle,
      None,
      support.schema_done("observer", ["parent", "child", "grand"], []),
    )
  support.assert_lookup_string(handle, observer_id, "parent", "p")
  support.assert_lookup_string(handle, observer_id, "child", "c")
  support.assert_lookup_string(handle, observer_id, "grand", "g")
  support.settle_stable(handle)

  support.retire_ok(handle, observer_id)
  support.retire_ok(handle, parent_id)
  support.settle_stable(handle)
}

pub fn retire_child_then_parent_cleanup_is_idempotent_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)

  support.retire_ok(handle, child_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
  support.assert_lookup_string(handle, parent_id, "parent", "p")

  support.retire_ok(handle, parent_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, parent_id, "parent")
}

pub fn retire_parent_tears_down_full_subtree_test() -> Nil {
  let assert Ok(handle) = core.start()
  let report = process.new_ref()
  let #(parent_id, child_id, grand_id) = insert_tree(handle, report)

  support.retire_ok(handle, parent_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, parent_id, "parent")
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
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
    |> eff.required(["child", "grand"])
    |> eff.build()
  let observer_id = support.insert_ok(handle, None, observer)

  let child = child_provider_schema(report)
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      parent_gated_effect(child, report, gate_report, support.once(eff.Abort))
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
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
  support.assert_lookup_none(handle, observer_id, "child")
  support.assert_lookup_none(handle, parent_id, "parent")
  support.settle_stable(handle)

  support.retire_ok(handle, parent_id)
  support.retire_ok(handle, observer_id)
  support.settle_stable(handle)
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
    |> eff.required(["child", "grand"])
    |> eff.build()
  let observer_id = support.insert_ok(handle, None, observer)

  let child = child_provider_schema(report)
  let parent =
    eff.schema("parent", fn() -> eff.Effect {
      parent_gated_effect(
        child,
        report,
        gate_report,
        eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
          panic as "parent-boom"
        }),
      )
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
  assert support.has_component_crash(outcome.errors, parent_id)
  assert !support.has_component_crash(outcome.errors, observer_id)
  assert process.receive(events, 3000) == Ok("observer-undone")
  support.assert_unknown(handle, parent_id, "parent")
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
  support.assert_lookup_none(handle, observer_id, "child")
  support.settle_stable(handle)

  let fresh_id = insert_provider(handle, None, "fresh", "fresh", "ok")
  support.assert_lookup_string(handle, fresh_id, "fresh", "ok")
  support.retire_ok(handle, observer_id)
  support.retire_ok(handle, fresh_id)
  support.settle_stable(handle)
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
        #(eff.RunCustom(child_run), child_after)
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
        #(eff.Instantiate(child), parent_after)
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
  assert support.has_component_crash(outcome.errors, child_id)
  let poll_errors = await_removed(handle, parent_id, "parent")
  let assert Ok(settled) = core.settle(handle)
  let errors =
    list.append(list.append(outcome.errors, poll_errors), settled.errors)
  assert support.has_component_crash(errors, parent_id)
  assert settled.value == protocol.Stable
  support.assert_unknown(handle, parent_id, "parent")
  support.assert_unknown(handle, child_id, "child")

  let fresh_id = insert_provider(handle, None, "fresh", "fresh", "ok")
  support.assert_lookup_string(handle, fresh_id, "fresh", "ok")
}

fn await_removed(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
) -> List(protocol.EnvError) {
  let delay = process.new_ref()
  await_removed_loop(handle, caller, key, delay, 100, [])
}

fn await_removed_loop(
  handle: core.CoreHandle,
  caller: ComponentId,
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
  let parent_id = support.insert_ok(handle, None, parent)
  let child_id = collect_ids_single(report)
  support.assert_lookup_string(handle, child_id, "childkey", "c1")

  let assert Ok(replaced) =
    core.replace(handle, child_id, leaf_provider("childkey", "c2"))
  assert replaced.errors == []
  let replacement_id = replaced.value
  assert replacement_id != child_id
  support.assert_lookup_string(handle, replacement_id, "childkey", "c2")
  support.settle_stable(handle)

  support.retire_ok(handle, parent_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, parent_id, "parentkey")
  support.assert_unknown(handle, replacement_id, "childkey")
}

pub fn supervisor_stop_terminates_components_test() -> Nil {
  let assert Ok(supervised) = supervisor.start()
  let observed = process.new_ref()
  let capture = fn(_arg: OperationArg, current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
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
  support.insert_ok(supervised.core, None, provider)
  let caller =
    eff.schema("caller", fn() -> eff.Effect {
      support.once(eff.Call(key: "k", op: "capture", arg: dynamic.nil()))
    })
    |> eff.required(["k"])
    |> eff.build()
  support.insert_ok(supervised.core, None, caller)
  let assert Ok(provider_pid) = process.receive(observed, 3000)
  support.assert_all_down_after([provider_pid], fn() {
    supervisor.stop(supervised)
  })
}

pub fn inserted_child_under_parent_removed_on_parent_retire_test() -> Nil {
  let assert Ok(handle) = core.start()
  let parent_id = insert_provider(handle, None, "parent", "parent", "p")
  let child_id = insert_provider(handle, Some(parent_id), "child", "child", "c")
  let grand_id = insert_provider(handle, Some(child_id), "grand", "grand", "g")
  let other_id = insert_provider(handle, None, "unrelated", "u", "u")
  support.assert_lookup_string(handle, child_id, "child", "c")
  support.assert_lookup_string(handle, grand_id, "grand", "g")

  support.retire_ok(handle, parent_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, parent_id, "parent")
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
  support.assert_lookup_string(handle, other_id, "u", "u")

  support.retire_ok(handle, other_id)
  support.settle_stable(handle)
}

pub fn parent_dependency_provider_change_unload_retires_attached_descendants_test() -> Nil {
  let assert Ok(handle) = core.start()
  let dep_id = insert_provider(handle, None, "dep", "dep", "d")
  let parent_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("parent", ["dep"], [
        #("parentkey", dynamic.string("p")),
      ]),
    )
  let child_id = insert_provider(handle, Some(parent_id), "child", "child", "c")
  let grand_id = insert_provider(handle, Some(child_id), "grand", "grand", "g")
  let unrelated_id =
    insert_provider(handle, None, "unrelated", "unrelated", "u")

  support.assert_lookup_string(handle, parent_id, "parentkey", "p")
  support.assert_lookup_string(handle, child_id, "child", "c")
  support.assert_lookup_string(handle, grand_id, "grand", "g")

  support.retire_ok(handle, dep_id)
  support.settle_stable(handle)
  support.assert_unknown(handle, dep_id, "dep")
  support.assert_unknown(handle, child_id, "child")
  support.assert_unknown(handle, grand_id, "grand")
  support.assert_lookup_none(handle, parent_id, "parentkey")
  support.assert_lookup_string(handle, unrelated_id, "unrelated", "u")

  support.retire_ok(handle, parent_id)
  support.retire_ok(handle, unrelated_id)
  support.settle_stable(handle)
}
