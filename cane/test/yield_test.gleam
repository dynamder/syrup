import cane/component
import cane/component_id.{type ComponentId}
import cane/component_schema as cs
import cane/core
import cane/effect as eff
import cane/key.{type Key, type KeySchema, default_namespace, key_schema}
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import cane/symbol_table.{type OperationArg, type Value}
import cane/yield
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/string
import support

fn decode_int(value: Value) -> Result(Int, String) {
  case decode.run(value, decode.int) {
    Ok(number) -> Ok(number)
    Error(_) -> Error("expected int")
  }
}

fn decode_string(value: Value) -> Result(String, String) {
  case decode.run(value, decode.string) {
    Ok(text) -> Ok(text)
    Error(_) -> Error("expected string")
  }
}

fn self_pid() -> process.Pid {
  process.subject_pid(process.new_ref())
}

fn stall() -> Nil {
  let blocker = process.new_ref()
  let _ = process.receive(blocker, 60_000)
  Nil
}

fn counter_schema(contract: KeySchema) -> eff.ComponentSchema {
  cs.new("counter-provider")
  |> cs.provides([contract])
  |> cs.operation(
    contract,
    "bump",
    cs.write(fn(_arg: OperationArg, current: Value) {
      case decode_int(current) {
        Error(reason) -> Error(reason)
        Ok(number) -> {
          let next = number + 1
          Ok(#(process.to_dynamic(next), process.to_dynamic(next)))
        }
      }
    }),
  )
  |> cs.start(fn(handle: yield.Handle) -> Nil {
    let _ = yield.yield(handle, fn() { eff.provide(contract, 0) })
    Nil
  })
  |> cs.build()
}

fn provider_schema(
  contract: KeySchema,
  value: String,
  reads: process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("provider-" <> contract.name)
  |> cs.in_namespace(contract.namespace)
  |> cs.provides([contract])
  |> cs.operation(
    contract,
    "get",
    cs.read(fn(current: Value) {
      process.send(reads, value)
      Ok(current)
    }),
  )
  |> cs.start(fn(handle: yield.Handle) -> Nil {
    let _ = yield.yield(handle, fn() { eff.provide(contract, value) })
    Nil
  })
  |> cs.build()
}

fn observer_schema(
  service: KeySchema,
  observed: KeySchema,
) -> eff.ComponentSchema {
  cs.new("observer")
  |> cs.in_namespace(observed.namespace)
  |> cs.requires([service])
  |> cs.provides([observed])
  |> cs.start(fn(handle: yield.Handle) -> Nil {
    let feedback =
      yield.yield(handle, fn() { eff.Call(service.name, "get", dynamic.nil()) })
    case eff.decode_outcome(decode_string, feedback) {
      Ok(text) -> {
        let _ = yield.yield(handle, fn() { eff.provide(observed, text) })
        Nil
      }
      Error(_) -> {
        let _ = yield.yield(handle, fn() { eff.Abort })
        Nil
      }
    }
  })
  |> cs.build()
}

pub fn construction_is_lazy_test() -> Nil {
  let started = process.new_ref()
  let thunk_ran = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(started, "started")
    let _ =
      yield.yield(handle, fn() {
        process.send(thunk_ran, "thunk")
        eff.Done
      })
    Nil
  }
  let _ = yield.run(body)
  let _ = cs.new("lazy") |> cs.start(body) |> cs.build()
  assert process.receive(started, 100) == Error(Nil)
  assert process.receive(thunk_ran, 100) == Error(Nil)
  Nil
}

type FakeCoreState {
  FakeCoreState(
    events: process.ActorRef(protocol.CoreMessage),
    providers: dict.Dict(Key, ComponentId),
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
      process.send(reply, Ok(state.providers))
      actor.continue(state)
    }
    protocol.ComponentRequestedProviderHandle(reply, provider) -> {
      process.send(
        state.events,
        protocol.ComponentRequestedProviderHandle(reply, provider),
      )
      process.send(reply, Error(Nil))
      actor.continue(state)
    }
    protocol.ComponentRequestedSubtreeRetirement(reply, _) -> {
      process.send(reply, Nil)
      actor.continue(state)
    }
    _ -> actor.continue(state)
  }
}

fn start_fake_core(
  providers: dict.Dict(Key, ComponentId),
) -> #(
  process.ActorRef(protocol.CoreMessage),
  process.ActorRef(protocol.CoreMessage),
) {
  let events = process.new_ref()
  let state = FakeCoreState(events, providers)
  let init = fn(_: process.ActorRef(protocol.CoreMessage)) -> FakeCoreState {
    state
  }
  let assert Ok(started) = rt.start_and_link_to(init, handle_fake_core, None)
  #(started.data, events)
}

fn collect_waited_until_active(
  events: process.ActorRef(protocol.CoreMessage),
  waited: Int,
) -> Int {
  case process.receive(events, 2000) {
    Ok(protocol.ComponentReportedEvent(protocol.ComponentEnteredActiveState(
      _,
      _,
    ))) -> waited
    Ok(protocol.ComponentReportedEvent(protocol.ComponentWaitedForCustomResult(
      _,
    ))) -> collect_waited_until_active(events, waited + 1)
    Ok(_) -> collect_waited_until_active(events, waited)
    Error(_) -> panic as "missing active state"
  }
}

fn drain_ref(ref: process.ActorRef(Nil), count: Int) -> Int {
  case process.receive(ref, 50) {
    Ok(_) -> drain_ref(ref, count + 1)
    Error(_) -> count
  }
}

pub fn one_op_per_advance_test() -> Nil {
  let assert [id] = support.allocate_ids(1)
  let #(core_ref, events) = start_fake_core(dict.new())
  let ops = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          process.send(ops, Nil)
          dynamic.nil()
        })
      })
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          process.send(ops, Nil)
          dynamic.nil()
        })
      })
    Nil
  }
  let schema =
    eff.schema("advance-checker", fn() { yield.run(body) }) |> eff.build()
  let handle = support.start_component(id, schema, core_ref)
  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  let waited = collect_waited_until_active(events, 0)
  let payload_ops = drain_ref(ops, 0)
  let advances = waited + 1
  process.println(
    "[yield] advances="
    <> int.to_string(advances)
    <> " waited="
    <> int.to_string(waited)
    <> " payload_ops="
    <> int.to_string(payload_ops),
  )
  assert advances == 6
  assert waited == 5
  assert payload_ops == 2
  Nil
}

pub fn lazy_thunk_order_and_worker_site_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(own) = key_schema(default_namespace(), "yield_order_one", [])
  let assert Ok(other) = key_schema(default_namespace(), "yield_order_two", [])
  let body_pid_ref = process.new_ref()
  let thunk_pids = process.new_ref()
  let order = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(body_pid_ref, self_pid())
    process.send(order, "before-1")
    let _ =
      yield.yield(handle, fn() {
        process.send(thunk_pids, self_pid())
        process.send(order, "thunk-1")
        eff.provide(own, "1")
      })
    process.send(order, "after-1")
    process.send(order, "before-2")
    let _ =
      yield.yield(handle, fn() {
        process.send(thunk_pids, self_pid())
        process.send(order, "thunk-2")
        eff.provide(other, "2")
      })
    process.send(order, "after-2")
    Nil
  }
  let schema =
    cs.new("ordered")
    |> cs.provides([own, other])
    |> cs.start(body)
    |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(body_pid_ref, 1000)
  let assert Ok(first_pid) = process.receive(thunk_pids, 1000)
  let assert Ok(second_pid) = process.receive(thunk_pids, 1000)
  assert process.receive(order, 1000) == Ok("before-1")
  assert process.receive(order, 1000) == Ok("thunk-1")
  assert process.receive(order, 1000) == Ok("after-1")
  assert process.receive(order, 1000) == Ok("before-2")
  assert process.receive(order, 1000) == Ok("thunk-2")
  assert process.receive(order, 1000) == Ok("after-2")
  assert first_pid == body_pid
  assert second_pid == body_pid
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

fn bump_to_three(
  handle: yield.Handle,
  key: String,
  rounds: Int,
  last: Int,
) -> Int {
  case last >= 3 {
    True -> rounds
    False -> {
      let feedback =
        yield.yield(handle, fn() { eff.Call(key, "bump", dynamic.nil()) })
      let next = case eff.decode_outcome(decode_int, feedback) {
        Ok(number) -> number
        Error(_) -> 100
      }
      bump_to_three(handle, key, rounds + 1, next)
    }
  }
}

pub fn recursive_loop_with_state_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(counter) =
    key_schema(default_namespace(), "yield_counter", ["bump"])
  let assert Ok(provider_out) =
    core.insert(runtime, None, counter_schema(counter))
  assert provider_out.errors == []
  let rounds_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    let rounds = bump_to_three(handle, counter.name, 0, 0)
    process.send(rounds_ref, rounds)
    Nil
  }
  let consumer =
    cs.new("recursive-loop")
    |> cs.requires([counter])
    |> cs.start(body)
    |> cs.build()
  let assert Ok(consumer_out) = core.insert(runtime, None, consumer)
  assert consumer_out.errors == []
  assert process.receive(rounds_ref, 1000) == Ok(3)
  let assert Ok(counter_lookup) =
    core.lookup(runtime, provider_out.value, counter.name)
  assert counter_lookup.errors == []
  let assert Some(value) = counter_lookup.value
  assert decode_int(value) == Ok(3)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  Nil
}

pub fn end_to_end_observer_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(service) =
    key_schema(default_namespace(), "yield_service", ["get"])
  let assert Ok(observed) =
    key_schema(default_namespace(), "yield_observed", [])
  let reads = process.new_ref()
  let provider = provider_schema(service, "hello", reads)
  let observer = observer_schema(service, observed)
  let assert Ok(provider_out) = core.insert(runtime, None, provider)
  assert provider_out.errors == []
  let assert Ok(observer_out) = core.insert(runtime, None, observer)
  assert observer_out.errors == []
  let assert Ok(lookup) =
    core.lookup(runtime, observer_out.value, observed.name)
  assert lookup.errors == []
  let assert Some(value) = lookup.value
  assert decode_string(value) == Ok("hello")
  assert process.receive(reads, 500) == Ok("hello")
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert settled.value == protocol.Stable
  Nil
}

pub fn implicit_done_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(probe) =
    key_schema(default_namespace(), "yield_implicit_probe", [])
  let pid_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { eff.provide(probe, "implicit") })
    Nil
  }
  let schema =
    cs.new("implicit") |> cs.provides([probe]) |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  let assert Ok(lookup) = core.lookup(runtime, out.value, probe.name)
  assert lookup.errors == []
  let assert Some(value) = lookup.value
  assert decode_string(value) == Ok("implicit")
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

pub fn explicit_done_never_resumes_body_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(probe) = key_schema(default_namespace(), "yield_done_probe", [])
  let pid_ref = process.new_ref()
  let after = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { eff.provide(probe, "done") })
    let _ = yield.yield(handle, fn() { eff.Done })
    process.send(after, "after-done")
    Nil
  }
  let schema =
    cs.new("doner") |> cs.provides([probe]) |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  assert process.receive(after, 250) == Error(Nil)
  let assert Ok(lookup) = core.lookup(runtime, out.value, probe.name)
  assert lookup.errors == []
  let assert Some(value) = lookup.value
  assert decode_string(value) == Ok("done")
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

pub fn abort_never_resumes_body_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(probe) =
    key_schema(default_namespace(), "yield_abort_probe", [])
  let pid_ref = process.new_ref()
  let after = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { eff.Abort })
    process.send(after, "after-abort")
    Nil
  }
  let schema =
    cs.new("aborter") |> cs.provides([probe]) |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  assert process.receive(after, 250) == Error(Nil)
  let assert Ok(lookup) = core.lookup(runtime, out.value, probe.name)
  assert lookup.errors == []
  assert lookup.value == None
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

fn assert_flat_reason(reason: String, expected: String) -> Nil {
  assert string.contains(reason, expected)
  assert list.length(string.split(reason, "gleam_error => panic")) == 2
  Nil
}

pub fn body_panic_exposes_flat_error_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(probe) =
    key_schema(default_namespace(), "yield_panic_probe", [])
  let pid_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { eff.provide(probe, "before") })
    panic as "body-boom"
  }
  let schema =
    cs.new("panicker") |> cs.provides([probe]) |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  process.println("[yield] body panic errors: " <> string.inspect(out.errors))
  let assert [protocol.CustomFailed(_, reason)] = out.errors
  assert_flat_reason(reason, "yield body failed: body-boom")
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

pub fn thunk_panic_exposes_flat_error_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let pid_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { panic as "thunk-boom" })
    Nil
  }
  let schema = cs.new("thunk-panicker") |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  process.println("[yield] thunk panic errors: " <> string.inspect(out.errors))
  let assert [protocol.CustomFailed(_, reason)] = out.errors
  assert_flat_reason(reason, "yield thunk failed: thunk-boom")
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

pub fn step_timeout_exposes_flat_error_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(own) = key_schema(default_namespace(), "yield_timeout_key", [])
  let pid_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ = yield.yield(handle, fn() { eff.provide(own, "v") })
    let _ = stall()
    Nil
  }
  let schema =
    cs.new("timeout-component")
    |> cs.provides([own])
    |> cs.start(body)
    |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  process.println("[yield] step timeout errors: " <> string.inspect(out.errors))
  let assert [protocol.CustomFailed(_, reason)] = out.errors
  assert_flat_reason(reason, "yield step timeout after 3000ms")
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

fn await_unloading(
  events: process.ActorRef(protocol.CoreMessage),
  id: ComponentId,
  timeout_ms: Int,
) -> List(protocol.EnvError) {
  case process.receive(events, timeout_ms) {
    Ok(protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
      found,
      errors,
      _,
    ))) ->
      case found == id {
        True -> errors
        False -> await_unloading(events, id, timeout_ms)
      }
    Ok(_) -> await_unloading(events, id, timeout_ms)
    Error(_) -> panic as "missing unloading event"
  }
}

fn await_unloading_timed(
  events: process.ActorRef(protocol.CoreMessage),
  id: ComponentId,
  timeouts: Int,
) -> #(List(protocol.EnvError), Int) {
  case process.receive(events, 10) {
    Ok(protocol.ComponentReportedEvent(protocol.ComponentEnteredUnloadingState(
      found,
      errors,
      _,
    ))) ->
      case found == id {
        True -> #(errors, timeouts)
        False -> await_unloading_timed(events, id, timeouts)
      }
    Ok(_) -> await_unloading_timed(events, id, timeouts)
    Error(_) -> await_unloading_timed(events, id, timeouts + 1)
  }
}

fn await_inactive(
  events: process.ActorRef(protocol.CoreMessage),
  id: ComponentId,
  timeout_ms: Int,
) -> List(protocol.EnvError) {
  case process.receive(events, timeout_ms) {
    Ok(protocol.ComponentReportedEvent(protocol.ComponentEnteredInactiveState(
      found,
      errors,
    ))) ->
      case found == id {
        True -> errors
        False -> await_inactive(events, id, timeout_ms)
      }
    Ok(_) -> await_inactive(events, id, timeout_ms)
    Error(_) -> panic as "missing inactive event"
  }
}

fn assert_no_provider_handle(
  events: process.ActorRef(protocol.CoreMessage),
) -> Nil {
  case process.receive(events, 100) {
    Ok(protocol.ComponentRequestedProviderHandle(_, _)) ->
      panic as "provider handle requested for abandoned effect"
    Ok(_) -> assert_no_provider_handle(events)
    Error(_) -> Nil
  }
}

pub fn stop_during_spin_cleans_body_test() -> Nil {
  let assert [id] = support.allocate_ids(1)
  let #(core_ref, events) = start_fake_core(dict.new())
  let pid_ref = process.new_ref()
  let undo = process.new_ref()
  let spinning = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          eff.register_undo(fn() { process.send(undo, "author-undo") })
          dynamic.nil()
        })
      })
    process.send(spinning, "spinning")
    let _ = stall()
    Nil
  }
  let schema = cs.new("spinner") |> cs.start(body) |> cs.build()
  let handle = support.start_component(id, schema, core_ref)
  component.send(handle, protocol.CoreRequestedComponentLoad(dict.new()))
  let assert Ok(body_pid) = process.receive(pid_ref, 1500)
  assert process.receive(spinning, 1500) == Ok("spinning")
  component.send(handle, protocol.CoreRequestedComponentStop)
  let #(errors, timeouts) = await_unloading_timed(events, id, 0)
  assert errors == []
  assert timeouts >= 150
  assert timeouts <= 450
  assert_no_provider_handle(events)
  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  let inactive_errors = await_inactive(events, id, 1500)
  assert inactive_errors == []
  assert process.receive(undo, 1000) == Ok("author-undo")
  assert_all_down([body_pid])
  Nil
}

type ProvidersMessage {
  SetProviders(dict.Dict(Key, ComponentId), process.ActorRef(Nil))
  GetProviders(process.ActorRef(dict.Dict(Key, ComponentId)))
}

fn start_providers(
  initial: dict.Dict(Key, ComponentId),
) -> process.ActorRef(ProvidersMessage) {
  let init = fn(_: process.ActorRef(ProvidersMessage)) { initial }
  let handler = fn(
    state: dict.Dict(Key, ComponentId),
    message: ProvidersMessage,
  ) -> actor.Next(dict.Dict(Key, ComponentId), ProvidersMessage) {
    case message {
      SetProviders(next, ack) -> {
        process.send(ack, Nil)
        actor.continue(next)
      }
      GetProviders(reply) -> {
        process.send(reply, state)
        actor.continue(state)
      }
    }
  }
  let assert Ok(started) = rt.start_and_link_to(init, handler, None)
  started.data
}

type SwitchingCoreState {
  SwitchingCoreState(
    events: process.ActorRef(protocol.CoreMessage),
    providers: process.ActorRef(ProvidersMessage),
  )
}

fn handle_switching_core(
  state: SwitchingCoreState,
  message: protocol.CoreMessage,
) -> actor.Next(SwitchingCoreState, protocol.CoreMessage) {
  case message {
    protocol.ComponentReportedEvent(event) -> {
      process.send(state.events, protocol.ComponentReportedEvent(event))
      actor.continue(state)
    }
    protocol.ComponentRequestedCurrentDependencyProviders(reply, _) -> {
      case
        process.safe_call(
          state.providers,
          1000,
          fn(reply_providers: process.ActorRef(dict.Dict(Key, ComponentId))) -> ProvidersMessage {
            GetProviders(reply_providers)
          },
        )
      {
        Ok(providers) -> process.send(reply, Ok(providers))
        Error(_) -> process.send(reply, Error(Nil))
      }
      actor.continue(state)
    }
    protocol.ComponentRequestedProviderHandle(reply, provider) -> {
      process.send(
        state.events,
        protocol.ComponentRequestedProviderHandle(reply, provider),
      )
      process.send(reply, Error(Nil))
      actor.continue(state)
    }
    _ -> actor.continue(state)
  }
}

fn start_switching_core(
  providers: process.ActorRef(ProvidersMessage),
) -> #(
  process.ActorRef(protocol.CoreMessage),
  process.ActorRef(protocol.CoreMessage),
) {
  let events = process.new_ref()
  let state = SwitchingCoreState(events, providers)
  let init = fn(_: process.ActorRef(protocol.CoreMessage)) -> SwitchingCoreState {
    state
  }
  let assert Ok(started) =
    rt.start_and_link_to(init, handle_switching_core, None)
  #(started.data, events)
}

pub fn abandon_chain_unloads_and_cleans_body_test() -> Nil {
  let assert [consumer_id, provider_id] = support.allocate_ids(2)
  let assert Ok(dep) =
    key_schema(default_namespace(), "yield_abandon_dep", ["get"])
  let initial = dict.from_list([#(dep.name, provider_id)])
  let providers = start_providers(initial)
  let #(core_ref, events) = start_switching_core(providers)
  let pid_ref = process.new_ref()
  let gate_entered = process.new_ref()
  let order = process.new_ref()
  let continued = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          eff.register_undo(fn() { process.send(order, "author-undo") })
          let release = process.new_ref()
          process.send(gate_entered, release)
          let _ = process.receive(release, 5000)
          dynamic.nil()
        })
      })
    process.send(continued, "continued")
    Nil
  }
  let schema =
    cs.new("abandoned")
    |> cs.requires([dep])
    |> cs.start(body)
    |> cs.build()
  let handle = support.start_component(consumer_id, schema, core_ref)
  component.send(handle, protocol.CoreRequestedComponentLoad(initial))
  let assert Ok(release) = process.receive(gate_entered, 2000)
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  let assert Ok(_) =
    process.safe_call(
      providers,
      1000,
      fn(reply: process.ActorRef(Nil)) -> ProvidersMessage {
        SetProviders(dict.new(), reply)
      },
    )
  process.send(release, Nil)
  let errors = await_unloading(events, consumer_id, 2000)
  assert errors == []
  assert_no_provider_handle(events)
  component.send(handle, protocol.CoreGrantedUnloadContinuation)
  let inactive_errors = await_inactive(events, consumer_id, 2000)
  assert inactive_errors == []
  assert process.receive(order, 1000) == Ok("author-undo")
  assert process.receive(continued, 200) == Error(Nil)
  assert_all_down([body_pid])
  Nil
}

pub fn undo_lifo_on_retire_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(ready) = key_schema(default_namespace(), "yield_undo_ready", [])
  let pid_ref = process.new_ref()
  let order = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          let result = "first"
          eff.register_undo(fn() { process.send(order, "undo:" <> result) })
          process.send(order, "ran:" <> result)
          dynamic.string(result)
        })
      })
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          let result = "second"
          eff.register_undo(fn() { process.send(order, "undo:" <> result) })
          process.send(order, "ran:" <> result)
          dynamic.string(result)
        })
      })
    Nil
  }
  let schema =
    cs.new("undo-lifo")
    |> cs.provides([ready])
    |> cs.start(body)
    |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  assert process.receive(order, 1000) == Ok("ran:first")
  assert process.receive(order, 1000) == Ok("ran:second")
  let assert Ok(retired) = core.retire(runtime, out.value)
  assert retired.errors == []
  assert process.receive(order, 1000) == Ok("undo:second")
  assert process.receive(order, 1000) == Ok("undo:first")
  assert process.receive(order, 100) == Error(Nil)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

pub fn undo_runs_on_abort_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let order = process.new_ref()
  let pid_ref = process.new_ref()
  let body = fn(handle: yield.Handle) -> Nil {
    process.send(pid_ref, self_pid())
    let _ =
      yield.yield(handle, fn() {
        eff.RunCustom(fn() {
          let result = "abort-result"
          eff.register_undo(fn() { process.send(order, "undo:" <> result) })
          process.send(order, "ran:" <> result)
          dynamic.string(result)
        })
      })
    let _ = yield.yield(handle, fn() { eff.Abort })
    Nil
  }
  let schema = cs.new("undo-abort") |> cs.start(body) |> cs.build()
  let assert Ok(out) = core.insert(runtime, None, schema)
  assert out.errors == []
  let assert Ok(body_pid) = process.receive(pid_ref, 1000)
  assert process.receive(order, 1000) == Ok("ran:abort-result")
  assert process.receive(order, 1000) == Ok("undo:abort-result")
  let assert Ok(settled) = core.settle(runtime)
  assert settled.errors == []
  assert_all_down([body_pid])
  Nil
}

type WatchMessage {
  Watch(process.Pid)
  WatcherSawDown(process.Pid, String)
  WatcherShutdown
}

type WatchState {
  WatchState(report: process.ActorRef(#(process.Pid, String)))
}

fn start_watcher() -> #(
  process.ActorRef(WatchMessage),
  process.ActorRef(#(process.Pid, String)),
) {
  let report = process.new_ref()
  let ready = process.new_ref()
  let init = fn(subject: process.ActorRef(WatchMessage)) -> Result(
    WatchState,
    String,
  ) {
    process.send(ready, subject)
    Ok(WatchState(report))
  }
  let handler = fn(state: WatchState, message: WatchMessage) -> actor.Next(
    WatchState,
    WatchMessage,
  ) {
    case message {
      Watch(pid) -> {
        let _ = process.monitor(pid)
        actor.continue(state)
      }
      WatcherSawDown(pid, reason) -> {
        process.send(state.report, #(pid, reason))
        actor.continue(state)
      }
      WatcherShutdown -> actor.stop()
    }
  }
  let on_down = fn(
    pid: process.Pid,
    _monitor: process.MonitorRef,
    reason: String,
  ) -> WatchMessage {
    WatcherSawDown(pid, reason)
  }
  let assert Ok(_) = rt.start_child(5000, init, handler, on_down)
  let assert Ok(subject) = process.receive(ready, 1000)
  #(subject, report)
}

fn collect_downs(
  report: process.ActorRef(#(process.Pid, String)),
  pids: List(process.Pid),
  acc: List(#(process.Pid, String)),
) -> List(#(process.Pid, String)) {
  let all_seen =
    list.all(pids, fn(pid) { list.any(acc, fn(pair) { pair.0 == pid }) })
  case all_seen {
    True -> acc
    False -> {
      let assert Ok(pair) = process.receive(report, 2500)
      collect_downs(report, pids, [pair, ..acc])
    }
  }
}

fn assert_all_down(pids: List(process.Pid)) -> Nil {
  assert pids != []
  let #(watcher, report) = start_watcher()
  list.each(pids, fn(pid) { process.send(watcher, Watch(pid)) })
  let collected = collect_downs(report, pids, [])
  let all_down =
    list.all(pids, fn(pid) { list.any(collected, fn(pair) { pair.0 == pid }) })
  assert all_down
  process.send(watcher, WatcherShutdown)
  Nil
}
