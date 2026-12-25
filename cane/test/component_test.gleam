import cane/component
import cane/component_id.{type ComponentId}
import cane/effect as eff
import cane/protocol
import cane/provider_index.{type DependencyProviders}
import cane/runtime/actor as rt
import cane/runtime/process
import gleam/dict
import gleam/dynamic
import gleam/option.{None, Some}
import gleam/otp/actor
import support

type RetireBehavior {
  RetireReply
  RetireIgnore
}

type FakeCoreState {
  FakeCoreState(
    events: process.ActorRef(protocol.CoreMessage),
    replies: List(Result(DependencyProviders(ComponentId), Nil)),
    fallback: Result(DependencyProviders(ComponentId), Nil),
    instantiate: Result(ComponentId, protocol.CoreError),
    retire: RetireBehavior,
  )
}

fn handle_fake_core(
  state: FakeCoreState,
  message: protocol.CoreMessage,
) -> actor.Next(FakeCoreState, protocol.CoreMessage) {
  case message {
    protocol.ComponentReportedEvent(event) -> {
      process.send(state.events, protocol.ComponentReportedEvent(event))
      actor.continue(state)
    }
    protocol.ComponentRequestedCurrentDependencyProviders(reply, _) -> {
      let #(reply_value, rest) = case state.replies {
        [next, ..rest] -> #(next, rest)
        [] -> #(state.fallback, [])
      }
      process.send(reply, reply_value)
      actor.continue(FakeCoreState(..state, replies: rest))
    }
    protocol.ComponentRequestedChildInstantiation(reply, _, _) -> {
      process.send(reply, state.instantiate)
      actor.continue(state)
    }
    protocol.ComponentRequestedSubtreeRetirement(reply, root) -> {
      process.send(
        state.events,
        protocol.ComponentRequestedSubtreeRetirement(reply, root),
      )
      case state.retire {
        RetireReply -> {
          process.send(reply, Nil)
          actor.continue(state)
        }
        RetireIgnore -> actor.continue(state)
      }
    }
    _ -> actor.continue(state)
  }
}

fn start_fake_core(
  replies: List(Result(DependencyProviders(ComponentId), Nil)),
  fallback: Result(DependencyProviders(ComponentId), Nil),
) -> #(
  process.ActorRef(protocol.CoreMessage),
  process.ActorRef(protocol.CoreMessage),
) {
  let assert [default_child] = support.allocate_ids(1)
  start_fake_core_with(Ok(default_child), RetireReply, replies, fallback)
}

fn start_fake_core_with(
  instantiate: Result(ComponentId, protocol.CoreError),
  retire: RetireBehavior,
  replies: List(Result(DependencyProviders(ComponentId), Nil)),
  fallback: Result(DependencyProviders(ComponentId), Nil),
) -> #(
  process.ActorRef(protocol.CoreMessage),
  process.ActorRef(protocol.CoreMessage),
) {
  let events = process.new_ref()
  let state = FakeCoreState(events:, replies:, fallback:, instantiate:, retire:)
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_: process.ActorRef(protocol.CoreMessage)) -> FakeCoreState { state },
      handle_fake_core,
      None,
    )
  #(started.data, events)
}

fn done_after_custom() -> eff.Effect {
  eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    case last {
      eff.Custom(_) -> #(eff.Done, support.done())
      _ -> #(eff.Abort, support.done())
    }
  })
}

pub fn component_owns_table_and_transitions_test() -> Result(
  protocol.CoreMessage,
  Nil,
) {
  let assert [id1] = support.allocate_ids(1)
  let #(core, events) = start_fake_core([], Ok(dict.new()))
  let started = process.new_ref()
  let run = fn() -> dynamic.Dynamic {
    let gate = process.new_ref()
    process.send(started, gate)
    let _ = process.receive(gate, 5000)
    dynamic.string("released")
  }
  let gated =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.RunCustom(run), done_after_custom())
    })
  let effect =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Provide("k", dynamic.string("hidden")), gated)
    })
  let schema =
    eff.schema("owner", fn() -> eff.Effect { effect })
    |> eff.provides(["k"])
    |> eff.build()
  let handle = support.start_component(id1, schema, core)

  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentWaitedForCustomResult(
        id1,
      )),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(Some(
    value,
  )))) = process.receive(events, 1000)
  assert support.decode_string(value) == Ok("hidden")
  component.send(handle, protocol.CoreRequestedKeyResolution("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentResolvedDependencyKey(
    None,
  ))) = process.receive(events, 1000)

  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredActiveState(id1, ["k"]),
      ),
    )
  component.send(handle, protocol.CoreRequestedKeyResolution("k"))
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentResolvedDependencyKey(Some(id1)),
      ),
    )

  component.send(handle, protocol.CoreRequestedComponentStop)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id1,
        [],
        False,
      )),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(Some(
    kept,
  )))) = process.receive(events, 1000)
  assert support.decode_string(kept) == Ok("hidden")
  component.send(handle, protocol.CoreRequestedKeyResolution("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentResolvedDependencyKey(
    None,
  ))) = process.receive(events, 1000)

  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredInactiveState(id1, []),
      ),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(
    None,
  ))) = process.receive(events, 1000)
}

pub fn component_loading_lands_custom_then_stops_test() -> Result(
  protocol.CoreMessage,
  Nil,
) {
  let assert [id2] = support.allocate_ids(1)
  let #(core, events) = start_fake_core([], Ok(dict.new()))
  let started = process.new_ref()
  let compensation = process.new_ref()
  let run = fn() -> dynamic.Dynamic {
    let gate = process.new_ref()
    process.send(started, gate)
    let _ = process.receive(gate, 5000)
    eff.register_undo(fn() -> Nil { process.send(compensation, "compensated") })
    dynamic.string("landed")
  }
  let after_custom =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Custom(_) -> #(
          eff.Provide("second", dynamic.string("no")),
          support.done(),
        )
        _ -> #(eff.Abort, support.done())
      }
    })
  let custom_action =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.RunCustom(run), after_custom)
    })
  let effect =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Provide("k", dynamic.string("hidden")), custom_action)
    })
  let schema =
    eff.schema("diverter", fn() -> eff.Effect { effect })
    |> eff.provides(["k", "second"])
    |> eff.build()
  let handle = support.start_component(id2, schema, core)

  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentWaitedForCustomResult(
        id2,
      )),
    )
  component.send(handle, protocol.CoreRequestedComponentStop)

  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id2,
        [],
        False,
      )),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(Some(
    _,
  )))) = process.receive(events, 1000)
  component.send(handle, protocol.CoreRequestedBindingRead("second"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(
    None,
  ))) = process.receive(events, 1000)

  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredInactiveState(id2, []),
      ),
    )
  assert process.receive(compensation, 1000) == Ok("compensated")
  component.send(handle, protocol.CoreRequestedBindingRead("k"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(
    None,
  ))) = process.receive(events, 1000)
}

pub fn loading_boundary_stops_on_dependency_provider_change_test() -> Nil {
  let assert [id1, id2, id3] = support.allocate_ids(3)
  let initial = dict.from_list([#("db", id1)])
  let changed = dict.from_list([#("db", id2)])
  let #(core, events) = start_fake_core([Ok(initial), Ok(changed)], Ok(changed))
  let second =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Provide("b", dynamic.string("two")), support.done())
    })
  let first =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Provide("a", dynamic.string("one")), second)
    })
  let schema =
    eff.schema("pipeline", fn() -> eff.Effect { first })
    |> eff.requires(["db"])
    |> eff.provides(["a", "b"])
    |> eff.build()
  let handle = support.start_component(id3, schema, core)
  component.send(handle, protocol.CoreRequestedComponentLoad(initial))

  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id3,
        [],
        False,
      )),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("b"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(
    None,
  ))) = process.receive(events, 1000)
  component.send(handle, protocol.CoreRequestedBindingRead("a"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(Some(
    _,
  )))) = process.receive(events, 1000)

  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredInactiveState(id3, []),
      ),
    )
  component.send(handle, protocol.CoreRequestedBindingRead("a"))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(
    None,
  ))) = process.receive(events, 1000)
  assert process.receive(events, 100) == Error(Nil)
}

type DyingCoreState {
  DyingCoreState(events: process.ActorRef(protocol.CoreMessage))
}

fn handle_dying_core(
  state: DyingCoreState,
  message: protocol.CoreMessage,
) -> actor.Next(DyingCoreState, protocol.CoreMessage) {
  case message {
    protocol.ComponentRequestedCurrentDependencyProviders(_, _) -> actor.stop()
    protocol.ComponentReportedEvent(event) -> {
      process.send(state.events, protocol.ComponentReportedEvent(event))
      actor.continue(state)
    }
    _ -> actor.stop()
  }
}

fn start_dying_core() -> process.ActorRef(protocol.CoreMessage) {
  let events = process.new_ref()
  let state = DyingCoreState(events)
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_: process.ActorRef(protocol.CoreMessage)) -> DyingCoreState { state },
      handle_dying_core,
      None,
    )
  started.data
}

pub fn component_core_query_failures_unload_without_crashing_test() -> Nil {
  let assert [id4, id5] = support.allocate_ids(2)
  let #(core, events) = start_fake_core([Error(Nil)], Ok(dict.new()))
  let schema = support.schema_done("observer", [], [])
  let handle = support.start_component(id4, schema, core)
  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id4,
        [protocol.CoreUnavailable(id4, "dependency providers unavailable")],
        True,
      )),
    )
  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredInactiveState(id4, []),
      ),
    )

  let dying = start_dying_core()
  let handle2 = support.start_component(id5, schema, dying)
  component.send(handle2, protocol.CoreRequestedComponentLoad(dict.new()))
  let reply = process.new_ref()
  component.send(
    handle2,
    protocol.ComponentRequestedBindingCall(
      reply,
      "k",
      "noop",
      dynamic.string("x"),
    ),
  )
  assert process.receive(reply, 1000) == Ok(Error("provider not active"))
}

fn instantiate_effect(child: eff.ComponentSchema) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Component(_) -> #(eff.Done, support.done())
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Instantiate(child), after)
  })
}

pub fn instantiate_failure_keeps_parent_and_child_attribution_test() -> Nil {
  let assert [id6, id7, id10] = support.allocate_ids(3)
  let child = support.schema_done("child", [], [])
  let schema =
    eff.schema("parent", fn() -> eff.Effect { instantiate_effect(child) })
    |> eff.build()
  let #(core, events) =
    start_fake_core_with(
      Error(protocol.CoreComponentStartFailed(id7, "factory failed")),
      RetireReply,
      [],
      Ok(dict.new()),
    )
  let handle = support.start_component(id6, schema, core)
  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id6,
        [protocol.InstantiateFailed(id6, Some(id7), "factory failed")],
        True,
      )),
    )

  let #(rejecting_core, rejecting_events) =
    start_fake_core_with(
      Error(
        protocol.CoreEnvError(protocol.InstantiateFailed(
          id10,
          None,
          "parent retired",
        )),
      ),
      RetireReply,
      [],
      Ok(dict.new()),
    )
  let handle2 = support.start_component(id10, schema, rejecting_core)
  component.send(handle2, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(rejecting_events, 1000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id10,
        [protocol.InstantiateFailed(id10, None, "parent retired")],
        True,
      )),
    )
}

pub fn retire_child_undo_reports_core_unavailable_test() -> Nil {
  let assert [id8, id7, id9] = support.allocate_ids(3)
  let child = support.schema_done("child", [], [])
  let schema =
    eff.schema("parent", fn() -> eff.Effect { instantiate_effect(child) })
    |> eff.build()
  let #(core, events) =
    start_fake_core_with(Ok(id7), RetireReply, [], Ok(dict.new()))
  let handle = support.start_component(id8, schema, core)
  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(events, 2000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredActiveState(id8, []),
      ),
    )
  component.send(handle, protocol.CoreRequestedComponentStop)
  assert process.receive(events, 2000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id8,
        [],
        False,
      )),
    )
  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  let assert Ok(protocol.ComponentRequestedSubtreeRetirement(_, subtree_root)) =
    process.receive(events, 2000)
  assert subtree_root == id7
  assert process.receive(events, 2000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredInactiveState(id8, []),
      ),
    )

  let #(dying_core, dying_events) =
    start_fake_core_with(Ok(id9), RetireIgnore, [], Ok(dict.new()))
  let handle2 = support.start_component(id8, schema, dying_core)
  component.send(handle2, protocol.CoreRequestedComponentLoad(dict.new()))
  assert process.receive(dying_events, 2000)
    == Ok(
      protocol.ComponentReportedEvent(
        protocol.ComponentEnteredActiveState(id8, []),
      ),
    )
  component.send(handle2, protocol.CoreRequestedComponentStop)
  assert process.receive(dying_events, 2000)
    == Ok(
      protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
        id8,
        [],
        False,
      )),
    )
  component.send(handle2, protocol.CoreGrantedUnloadContinuation)
  let assert Ok(protocol.ComponentRequestedSubtreeRetirement(_, subtree_root)) =
    process.receive(dying_events, 2000)
  assert subtree_root == id9
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentEnteredInactiveState(
    inactive_id,
    errors,
  ))) = process.receive(dying_events, 6000)
  assert inactive_id == id8
  assert errors == [protocol.CoreUnavailable(id8, "timeout")]
}
