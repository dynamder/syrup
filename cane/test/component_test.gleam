import cane/component
import cane/component/id.{type ComponentId}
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

fn await_event_timeout(
  events: process.ActorRef(protocol.CoreMessage),
  expected: protocol.ComponentEvent,
  timeout_ms: Int,
) -> Nil {
  assert process.receive(events, timeout_ms)
    == Ok(protocol.ComponentReportedEvent(expected))
  Nil
}

fn await_event(
  events: process.ActorRef(protocol.CoreMessage),
  expected: protocol.ComponentEvent,
) -> Nil {
  await_event_timeout(events, expected, 2000)
}

fn send_load(handle: component.ComponentHandle) -> Nil {
  component.send(
    handle,
    protocol.CoreRequestedComponentLoad(dict.new(), dict.new()),
  )
}

fn send_load_with(
  handle: component.ComponentHandle,
  providers: DependencyProviders(ComponentId),
) -> Nil {
  component.send(
    handle,
    protocol.CoreRequestedComponentLoad(providers, dict.new()),
  )
}

fn send_stop(handle: component.ComponentHandle) -> Nil {
  component.send(handle, protocol.CoreRequestedComponentStop)
}

fn send_continuation(handle: component.ComponentHandle) -> Nil {
  component.send(handle, protocol.CoreGrantedUnloadContinuation)
}

fn resolve_key(handle: component.ComponentHandle, key: String) -> Nil {
  component.send(handle, protocol.CoreRequestedKeyResolution(key))
  Nil
}

fn read_binding(
  handle: component.ComponentHandle,
  events: process.ActorRef(protocol.CoreMessage),
  key: String,
) -> dynamic.Dynamic {
  component.send(handle, protocol.CoreRequestedBindingRead(key))
  let assert Ok(protocol.ComponentReportedEvent(protocol.ComponentReturnedBindingValue(Some(
    value,
  )))) = process.receive(events, 2000)
  value
}

fn expect_binding(
  handle: component.ComponentHandle,
  events: process.ActorRef(protocol.CoreMessage),
  key: String,
  expected: String,
) -> Nil {
  assert support.decode_string(read_binding(handle, events, key))
    == Ok(expected)
}

fn expect_missing_binding(
  handle: component.ComponentHandle,
  events: process.ActorRef(protocol.CoreMessage),
  key: String,
) -> Nil {
  component.send(handle, protocol.CoreRequestedBindingRead(key))
  await_event(events, protocol.ComponentReturnedBindingValue(None))
}

fn expect_subtree_retirement(
  events: process.ActorRef(protocol.CoreMessage),
) -> ComponentId {
  let assert Ok(protocol.ComponentRequestedSubtreeRetirement(_, root)) =
    process.receive(events, 2000)
  root
}

pub fn component_owns_table_and_transitions_test() -> Nil {
  let assert [id1] = support.allocate_ids(1)
  let #(core, events) = start_fake_core([], Ok(dict.new()))
  let started = process.new_ref()
  let run = fn() -> dynamic.Dynamic {
    let gate = process.new_ref()
    process.send(started, gate)
    let _ = process.receive(gate, 5000)
    dynamic.string("released")
  }
  let effect =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(
        eff.Provide("k", dynamic.string("hidden")),
        support.custom_then_done_effect(run),
      )
    })
  let schema =
    eff.schema("owner", fn() -> eff.Effect { effect })
    |> eff.provides(["k"])
    |> eff.build()
  let handle = support.start_component(id1, schema, core)

  send_load(handle)
  await_event(events, protocol.ComponentWaitedForCustomResult(id1))
  expect_binding(handle, events, "k", "hidden")
  resolve_key(handle, "k")
  await_event(events, protocol.ComponentResolvedDependencyKey(None))

  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  await_event(events, protocol.ComponentEnteredActiveState(id1, ["k"]))
  resolve_key(handle, "k")
  await_event(events, protocol.ComponentResolvedDependencyKey(Some(id1)))

  send_stop(handle)
  await_event(events, protocol.ComponentEnteredUnloadingState(id1, [], False))
  expect_binding(handle, events, "k", "hidden")
  resolve_key(handle, "k")
  await_event(events, protocol.ComponentResolvedDependencyKey(None))

  send_continuation(handle)
  await_event(events, protocol.ComponentEnteredInactiveState(id1, []))
  expect_missing_binding(handle, events, "k")
}

pub fn component_loading_lands_custom_then_stops_test() -> Nil {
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

  send_load(handle)
  await_event(events, protocol.ComponentWaitedForCustomResult(id2))
  send_stop(handle)

  let assert Ok(gate) = process.receive(started, 1000)
  process.send(gate, Nil)
  await_event(events, protocol.ComponentEnteredUnloadingState(id2, [], False))
  let _ = read_binding(handle, events, "k")
  expect_missing_binding(handle, events, "second")

  send_continuation(handle)
  await_event(events, protocol.ComponentEnteredInactiveState(id2, []))
  assert process.receive(compensation, 1000) == Ok("compensated")
  expect_missing_binding(handle, events, "k")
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
    |> eff.required(["db"])
    |> eff.provides(["a", "b"])
    |> eff.build()
  let handle = support.start_component(id3, schema, core)
  send_load_with(handle, initial)

  await_event(events, protocol.ComponentEnteredUnloadingState(id3, [], False))
  expect_missing_binding(handle, events, "b")
  let _ = read_binding(handle, events, "a")

  send_continuation(handle)
  await_event(events, protocol.ComponentEnteredInactiveState(id3, []))
  expect_missing_binding(handle, events, "a")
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
  send_load(handle)
  await_event(
    events,
    protocol.ComponentEnteredUnloadingState(
      id4,
      [protocol.CoreUnavailable(id4, "dependency providers unavailable")],
      True,
    ),
  )
  send_continuation(handle)
  await_event(events, protocol.ComponentEnteredInactiveState(id4, []))

  let dying = start_dying_core()
  let handle2 = support.start_component(id5, schema, dying)
  send_load(handle2)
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
  send_load(handle)
  await_event(
    events,
    protocol.ComponentEnteredUnloadingState(
      id6,
      [protocol.InstantiateFailed(id6, Some(id7), "factory failed")],
      True,
    ),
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
  send_load(handle2)
  await_event(
    rejecting_events,
    protocol.ComponentEnteredUnloadingState(
      id10,
      [protocol.InstantiateFailed(id10, None, "parent retired")],
      True,
    ),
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
  send_load(handle)
  await_event(events, protocol.ComponentEnteredActiveState(id8, []))
  send_stop(handle)
  await_event(events, protocol.ComponentEnteredUnloadingState(id8, [], False))
  send_continuation(handle)
  assert expect_subtree_retirement(events) == id7
  await_event(events, protocol.ComponentEnteredInactiveState(id8, []))

  let #(dying_core, dying_events) =
    start_fake_core_with(Ok(id9), RetireIgnore, [], Ok(dict.new()))
  let handle2 = support.start_component(id8, schema, dying_core)
  send_load(handle2)
  await_event(dying_events, protocol.ComponentEnteredActiveState(id8, []))
  send_stop(handle2)
  await_event(
    dying_events,
    protocol.ComponentEnteredUnloadingState(id8, [], False),
  )
  send_continuation(handle2)
  assert expect_subtree_retirement(dying_events) == id9
  await_event_timeout(
    dying_events,
    protocol.ComponentEnteredInactiveState(id8, [
      protocol.CoreUnavailable(id8, "timeout"),
    ]),
    6000,
  )
}
