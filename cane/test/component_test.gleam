import cane/component
import cane/custom
import cane/effect as eff
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/ffi
import cane/step_result as sr
import cane/types
import gleam/dict.{type Dict}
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
    events: ffi.Subject(protocol.CoreMessage),
    replies: List(Result(Dict(String, Int), Nil)),
    fallback: Result(Dict(String, Int), Nil),
    instantiate: Result(types.ComponentId, types.CoreError),
    retire: RetireBehavior,
  )
}

fn handle_fake_core(
  state: FakeCoreState,
  message: protocol.CoreMessage,
) -> actor.Next(FakeCoreState, protocol.CoreMessage) {
  case message {
    protocol.FromComponent(event) -> {
      ffi.send(state.events, protocol.FromComponent(event))
      actor.continue(state)
    }
    protocol.CheckView(reply, _) -> {
      let #(reply_value, rest) = case state.replies {
        [next, ..rest] -> #(next, rest)
        [] -> #(state.fallback, [])
      }
      ffi.send(reply, reply_value)
      actor.continue(FakeCoreState(..state, replies: rest))
    }
    protocol.Instantiate(reply, _, _) -> {
      ffi.send(reply, state.instantiate)
      actor.continue(state)
    }
    protocol.RetireSubtree(reply, root) -> {
      ffi.send(state.events, protocol.RetireSubtree(reply, root))
      case state.retire {
        RetireReply -> {
          ffi.send(reply, Nil)
          actor.continue(state)
        }
        RetireIgnore -> actor.continue(state)
      }
    }
    _ -> actor.continue(state)
  }
}

fn start_fake_core(
  replies: List(Result(Dict(String, Int), Nil)),
  fallback: Result(Dict(String, Int), Nil),
) -> #(ffi.Subject(protocol.CoreMessage), ffi.Subject(protocol.CoreMessage)) {
  start_fake_core_with(Ok(0), RetireReply, replies, fallback)
}

fn start_fake_core_with(
  instantiate: Result(types.ComponentId, types.CoreError),
  retire: RetireBehavior,
  replies: List(Result(Dict(String, Int), Nil)),
  fallback: Result(Dict(String, Int), Nil),
) -> #(ffi.Subject(protocol.CoreMessage), ffi.Subject(protocol.CoreMessage)) {
  let events = ffi.new_subject()
  let state = FakeCoreState(events:, replies:, fallback:, instantiate:, retire:)
  let assert Ok(started) =
    rt.start_with_subject_linked(fn(_) { state }, handle_fake_core, None)
  #(started.data, events)
}

fn done_after_custom() -> eff.Effect {
  eff.Effect(fn(last) {
    case last {
      sr.Custom(_) -> #(eff.Done, support.done())
      _ -> #(eff.Abort, support.done())
    }
  })
}

pub fn component_owns_table_and_transitions_test() {
  let #(core, events) = start_fake_core([], Ok(dict.new()))
  let started = ffi.new_subject()
  let run = fn() {
    let gate = ffi.new_subject()
    ffi.send(started, gate)
    let _ = ffi.receive(gate, 5000)
    dynamic.string("released")
  }
  let gated =
    eff.Effect(fn(_) { #(eff.Next(eff.Custom(run)), done_after_custom()) })
  let effect =
    eff.Effect(fn(_) {
      #(eff.Next(eff.Provide("k", dynamic.string("hidden"))), gated)
    })
  let schema = eff.schema("owner", [], ["k"], fn() { effect })
  let handle = support.start_component(1, schema, core)

  component.send(handle, protocol.StartLoad(dict.new()))
  let assert Ok(protocol.FromComponent(protocol.LoadWaiting(1))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("k"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(Some(value)))) =
    ffi.receive(events, 1000)
  assert support.decode_string(value) == Ok("hidden")
  component.send(handle, protocol.ResolveKey("k"))
  let assert Ok(protocol.FromComponent(protocol.ResolvedKey(None))) =
    ffi.receive(events, 1000)

  let assert Ok(gate) = ffi.receive(started, 1000)
  ffi.send(gate, Nil)
  let assert Ok(protocol.FromComponent(protocol.BecameActive(1, ["k"]))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ResolveKey("k"))
  let assert Ok(protocol.FromComponent(protocol.ResolvedKey(Some(1)))) =
    ffi.receive(events, 1000)

  component.send(handle, protocol.BeginStop)
  let assert Ok(protocol.FromComponent(protocol.EnteredUnloading(1, [], False))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("k"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(Some(kept)))) =
    ffi.receive(events, 1000)
  assert support.decode_string(kept) == Ok("hidden")
  component.send(handle, protocol.ResolveKey("k"))
  let assert Ok(protocol.FromComponent(protocol.ResolvedKey(None))) =
    ffi.receive(events, 1000)

  component.send(handle, protocol.ContinueUnload)
  let assert Ok(protocol.FromComponent(protocol.BecameInactive(1, []))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("k"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(None))) =
    ffi.receive(events, 1000)
}

pub fn component_loading_lands_custom_then_stops_test() {
  let #(core, events) = start_fake_core([], Ok(dict.new()))
  let started = ffi.new_subject()
  let compensation = ffi.new_subject()
  let run = fn() {
    let gate = ffi.new_subject()
    ffi.send(started, gate)
    let _ = ffi.receive(gate, 5000)
    custom.register_undo(fn() { ffi.send(compensation, "compensated") })
    dynamic.string("landed")
  }
  let after_custom =
    eff.Effect(fn(last) {
      case last {
        sr.Custom(_) -> #(
          eff.Next(eff.Provide("second", dynamic.string("no"))),
          support.done(),
        )
        _ -> #(eff.Abort, support.done())
      }
    })
  let custom_step =
    eff.Effect(fn(_) { #(eff.Next(eff.Custom(run)), after_custom) })
  let effect =
    eff.Effect(fn(_) {
      #(eff.Next(eff.Provide("k", dynamic.string("hidden"))), custom_step)
    })
  let schema = eff.schema("diverter", [], ["k", "second"], fn() { effect })
  let handle = support.start_component(2, schema, core)

  component.send(handle, protocol.StartLoad(dict.new()))
  let assert Ok(protocol.FromComponent(protocol.LoadWaiting(2))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.BeginStop)

  let assert Ok(gate) = ffi.receive(started, 1000)
  ffi.send(gate, Nil)
  let assert Ok(protocol.FromComponent(protocol.EnteredUnloading(2, [], False))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("k"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(Some(_)))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("second"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(None))) =
    ffi.receive(events, 1000)

  component.send(handle, protocol.ContinueUnload)
  let assert Ok(protocol.FromComponent(protocol.BecameInactive(2, []))) =
    ffi.receive(events, 1000)
  assert ffi.receive(compensation, 1000) == Ok("compensated")
  component.send(handle, protocol.ReadBinding("k"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(None))) =
    ffi.receive(events, 1000)
}

pub fn loading_boundary_stops_on_view_change_test() {
  let initial = dict.from_list([#("db", 1)])
  let changed = dict.from_list([#("db", 2)])
  let #(core, events) = start_fake_core([Ok(initial), Ok(changed)], Ok(changed))
  let second =
    eff.Effect(fn(_) {
      #(eff.Next(eff.Provide("b", dynamic.string("two"))), support.done())
    })
  let first =
    eff.Effect(fn(_) {
      #(eff.Next(eff.Provide("a", dynamic.string("one"))), second)
    })
  let schema = eff.schema("pipeline", ["db"], ["a", "b"], fn() { first })
  let handle = support.start_component(3, schema, core)
  component.send(handle, protocol.StartLoad(initial))

  let assert Ok(protocol.FromComponent(protocol.EnteredUnloading(3, [], False))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("b"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(None))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("a"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(Some(_)))) =
    ffi.receive(events, 1000)

  component.send(handle, protocol.ContinueUnload)
  let assert Ok(protocol.FromComponent(protocol.BecameInactive(3, []))) =
    ffi.receive(events, 1000)
  component.send(handle, protocol.ReadBinding("a"))
  let assert Ok(protocol.FromComponent(protocol.BindingValue(None))) =
    ffi.receive(events, 1000)
  assert ffi.receive(events, 100) == Error(Nil)
}

type DyingCoreState {
  DyingCoreState(events: ffi.Subject(protocol.CoreMessage))
}

fn handle_dying_core(
  state: DyingCoreState,
  message: protocol.CoreMessage,
) -> actor.Next(DyingCoreState, protocol.CoreMessage) {
  case message {
    protocol.CheckView(_, _) -> actor.stop()
    protocol.FromComponent(event) -> {
      ffi.send(state.events, protocol.FromComponent(event))
      actor.continue(state)
    }
    _ -> actor.stop()
  }
}

fn start_dying_core() -> ffi.Subject(protocol.CoreMessage) {
  let events = ffi.new_subject()
  let state = DyingCoreState(events)
  let assert Ok(started) =
    rt.start_with_subject_linked(fn(_) { state }, handle_dying_core, None)
  started.data
}

pub fn component_core_query_failures_unload_without_crashing_test() {
  let #(core, events) = start_fake_core([Error(Nil)], Ok(dict.new()))
  let schema = support.schema_done("viewer", [], [])
  let handle = support.start_component(4, schema, core)
  component.send(handle, protocol.StartLoad(dict.new()))
  assert ffi.receive(events, 1000)
    == Ok(
      protocol.FromComponent(protocol.EnteredUnloading(
        4,
        [types.CoreUnavailable(4, "view unavailable")],
        True,
      )),
    )
  component.send(handle, protocol.ContinueUnload)
  assert ffi.receive(events, 1000)
    == Ok(protocol.FromComponent(protocol.BecameInactive(4, [])))

  let dying = start_dying_core()
  let handle2 = support.start_component(5, schema, dying)
  component.send(handle2, protocol.StartLoad(dict.new()))
  let reply = ffi.new_subject()
  component.send(
    handle2,
    protocol.Operate(reply, "k", "noop", dynamic.string("x")),
  )
  assert ffi.receive(reply, 1000) == Ok(Error("provider not active"))
}

fn instantiate_effect(child: eff.ComponentSchema) -> eff.Effect {
  let after =
    eff.Effect(fn(last) {
      case last {
        sr.Component(_) -> #(eff.Done, support.done())
        _ -> #(eff.Abort, support.done())
      }
    })
  eff.Effect(fn(_) { #(eff.Next(eff.Instantiate(child)), after) })
}

pub fn instantiate_failure_keeps_parent_and_child_attribution_test() {
  let child = support.schema_done("child", [], [])
  let schema = eff.schema("parent", [], [], fn() { instantiate_effect(child) })
  let #(core, events) =
    start_fake_core_with(
      Error(types.CoreComponentStartFailed(7, "factory failed")),
      RetireReply,
      [],
      Ok(dict.new()),
    )
  let handle = support.start_component(6, schema, core)
  component.send(handle, protocol.StartLoad(dict.new()))
  assert ffi.receive(events, 1000)
    == Ok(
      protocol.FromComponent(protocol.EnteredUnloading(
        6,
        [types.InstantiateFailed(6, Some(7), "factory failed")],
        True,
      )),
    )

  let #(rejecting_core, rejecting_events) =
    start_fake_core_with(
      Error(
        types.CoreEnvError(types.InstantiateFailed(10, None, "parent retired")),
      ),
      RetireReply,
      [],
      Ok(dict.new()),
    )
  let handle2 = support.start_component(10, schema, rejecting_core)
  component.send(handle2, protocol.StartLoad(dict.new()))
  assert ffi.receive(rejecting_events, 1000)
    == Ok(
      protocol.FromComponent(protocol.EnteredUnloading(
        10,
        [types.InstantiateFailed(10, None, "parent retired")],
        True,
      )),
    )
}

pub fn retire_child_undo_reports_core_unavailable_test() {
  let child = support.schema_done("child", [], [])
  let schema = eff.schema("parent", [], [], fn() { instantiate_effect(child) })
  let #(core, events) =
    start_fake_core_with(Ok(7), RetireReply, [], Ok(dict.new()))
  let handle = support.start_component(8, schema, core)
  component.send(handle, protocol.StartLoad(dict.new()))
  let assert Ok(protocol.FromComponent(protocol.BecameActive(8, []))) =
    ffi.receive(events, 2000)
  component.send(handle, protocol.BeginStop)
  let assert Ok(protocol.FromComponent(protocol.EnteredUnloading(8, [], False))) =
    ffi.receive(events, 2000)
  component.send(handle, protocol.ContinueUnload)
  let assert Ok(protocol.RetireSubtree(_, 7)) = ffi.receive(events, 2000)
  assert ffi.receive(events, 2000)
    == Ok(protocol.FromComponent(protocol.BecameInactive(8, [])))

  let #(dying_core, dying_events) =
    start_fake_core_with(Ok(9), RetireIgnore, [], Ok(dict.new()))
  let handle2 = support.start_component(8, schema, dying_core)
  component.send(handle2, protocol.StartLoad(dict.new()))
  let assert Ok(protocol.FromComponent(protocol.BecameActive(8, []))) =
    ffi.receive(dying_events, 2000)
  component.send(handle2, protocol.BeginStop)
  let assert Ok(protocol.FromComponent(protocol.EnteredUnloading(8, [], False))) =
    ffi.receive(dying_events, 2000)
  component.send(handle2, protocol.ContinueUnload)
  let assert Ok(protocol.RetireSubtree(_, 9)) = ffi.receive(dying_events, 2000)
  let assert Ok(protocol.FromComponent(protocol.BecameInactive(8, errors))) =
    ffi.receive(dying_events, 6000)
  assert errors == [types.CoreUnavailable(8, "timeout")]
}
