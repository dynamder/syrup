import cane/component
import cane/component_id.{type ComponentId}
import cane/component_schema as cs
import cane/core
import cane/effect as eff
import cane/env
import cane/key.{type Key, type KeySchema}
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import cane/symbol_table.{type OperationArg, type OperationOutcome, type Value}
import cane/yield
import gleam/dynamic.{type Dynamic, nil}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor

pub fn start_component(
  id: component_id.ComponentId,
  schema: eff.ComponentSchema,
  core: process.ActorRef(protocol.CoreMessage),
) -> component.ComponentHandle {
  let assert Ok(started) =
    component.start(component.StartArgs(
      id: id,
      schema: schema,
      core: core,
      parent: None,
    ))
  started.data
}

pub fn add_component(
  environment: env.Env,
  parent: Option(component_id.ComponentId),
  schema: eff.ComponentSchema,
  handle: component.ComponentHandle,
) -> #(env.Env, component_id.ComponentId) {
  let #(with_id, id) = env.allocate_id(environment)
  #(env.insert_component(with_id, id, parent, schema, handle), id)
}

pub fn done() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Done, done())
  })
}

pub fn once(action: eff.EffectOp) -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(action, done())
  })
}

pub fn decode_string(data: Dynamic) -> Result(String, String) {
  case decode.run(data, decode.string) {
    Ok(value) -> Ok(value)
    Error(_) -> Error("expected string")
  }
}

pub fn decode_int(data: Dynamic) -> Result(Int, String) {
  case decode.run(data, decode.int) {
    Ok(number) -> Ok(number)
    Error(_) -> Error("expected int")
  }
}

pub fn set_handler(
  arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  case decode_string(arg) {
    Ok(text) -> Ok(#(dynamic.string(text), dynamic.string("set")))
    Error(_) -> Error("bad arg")
  }
}

pub fn fail_handler(
  _arg: OperationArg,
  _current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  Error("rejected")
}

pub fn schema_done(
  name: String,
  deps: List(Key),
  provides: List(Key),
) -> eff.ComponentSchema {
  eff.schema(name, done)
  |> eff.required(deps)
  |> eff.provides(provides)
  |> eff.build()
}

pub fn provides_schema(
  name: String,
  deps: List(Key),
  entries: List(#(Key, Dynamic)),
) -> eff.ComponentSchema {
  let keys = list.map(entries, fn(entry: #(Key, Dynamic)) -> Key { entry.0 })
  eff.schema(name, fn() -> eff.Effect { provide_effect(entries) })
  |> eff.required(deps)
  |> eff.provides(keys)
  |> eff.build()
}

pub fn provide_effect(entries: List(#(Key, Dynamic))) -> eff.Effect {
  case entries {
    [] -> done()
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Provide(key, value), remaining_effect(rest))
      })
    }
  }
}

fn remaining_effect(entries: List(#(Key, Dynamic))) -> eff.Effect {
  case entries {
    [] ->
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Done, done())
      })
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Provide(key, value), remaining_effect(rest))
      })
    }
  }
}

pub fn provide_then_abort(key: Key, value: Dynamic) -> eff.Effect {
  let aborting =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Abort, done())
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Provide(key, value), aborting)
  })
}

pub fn custom_then_provide_effect(
  run: eff.Custom,
  key: Key,
  transform: fn(Dynamic) -> Dynamic,
) -> eff.Effect {
  let done_effect =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Done, done())
    })
  let after_custom =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Custom(value) -> #(eff.Provide(key, transform(value)), done_effect)
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.RunCustom(run), after_custom)
  })
}

pub fn allocate_ids(count: Int) -> List(component_id.ComponentId) {
  allocate_ids_loop(component_id.new_generator(), count, [])
}

fn allocate_ids_loop(
  generator: component_id.Generator,
  remaining: Int,
  acc: List(component_id.ComponentId),
) -> List(component_id.ComponentId) {
  case remaining <= 0 {
    True -> list.reverse(acc)
    False -> {
      let #(id, next) = component_id.allocate(generator)
      allocate_ids_loop(next, remaining - 1, [id, ..acc])
    }
  }
}

pub fn call_effect(key: Key) -> eff.Effect {
  once(eff.Call(key:, op: "noop", arg: nil()))
}

pub fn custom_then_done_effect(run: eff.Custom) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Custom(_) -> #(eff.Done, done())
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.RunCustom(run), after)
  })
}

pub fn counter_schema(contract: KeySchema) -> eff.ComponentSchema {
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

pub fn insert_ok(
  handle: core.CoreHandle,
  parent: Option(ComponentId),
  schema: eff.ComponentSchema,
) -> ComponentId {
  let assert Ok(out) = core.insert(handle, parent, schema)
  assert out.errors == []
  out.value
}

pub fn retire_ok(handle: core.CoreHandle, id: ComponentId) -> Nil {
  let assert Ok(out) = core.retire(handle, id)
  assert out.errors == []
  Nil
}

pub fn settle_ok(handle: core.CoreHandle) -> Nil {
  let assert Ok(out) = core.settle(handle)
  assert out.errors == []
  Nil
}

pub fn settle_stable(handle: core.CoreHandle) -> Nil {
  let assert Ok(out) = core.settle(handle)
  assert out.errors == []
  assert out.value == protocol.Stable
  Nil
}

pub fn lookup_value(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
) -> Dynamic {
  let assert Ok(out) = core.lookup(handle, caller, key)
  assert out.errors == []
  let assert Some(value) = out.value
  value
}

pub fn assert_lookup_string(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
  expected: String,
) -> Nil {
  let assert Ok(text) = decode_string(lookup_value(handle, caller, key))
  assert text == expected
}

pub fn assert_lookup_int(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
  expected: Int,
) -> Nil {
  let assert Ok(number) = decode_int(lookup_value(handle, caller, key))
  assert number == expected
}

pub fn assert_lookup_none(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
) -> Nil {
  let assert Ok(out) = core.lookup(handle, caller, key)
  assert out.errors == []
  assert out.value == None
}

pub fn assert_unknown(
  handle: core.CoreHandle,
  caller: ComponentId,
  key: String,
) -> Nil {
  let assert Error(error) = core.lookup(handle, caller, key)
  assert error == protocol.CoreEnvError(protocol.UnknownComponent(caller))
}

pub fn has_component_crash(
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

pub fn has_call_failed(
  errors: List(protocol.EnvError),
  id: ComponentId,
) -> Bool {
  list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CallFailed(failed, _, _) -> failed == id
      _ -> False
    }
  })
}

pub fn has_call_failed_reason(
  errors: List(protocol.EnvError),
  id: ComponentId,
  reason: String,
) -> Bool {
  list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CallFailed(failed, _, found) -> failed == id && found == reason
      _ -> False
    }
  })
}

pub fn has_undo_provider_missing(
  errors: List(protocol.EnvError),
  provider: ComponentId,
) -> Bool {
  list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.UndoProviderMissing(found, _) -> found == provider
      _ -> False
    }
  })
}

pub type CallerMessage {
  Call(run: fn() -> Nil)
}

fn caller_handler(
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

pub fn start_caller() -> process.ActorRef(CallerMessage) {
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_: process.ActorRef(CallerMessage)) -> Nil { Nil },
      caller_handler,
      None,
    )
  started.data
}

type WatchMessage {
  Watch(process.Pid)
  WatcherSawDown(process.Pid, String)
  WatcherShutdown
}

type WatchState {
  WatchState(
    report: process.ActorRef(#(process.Pid, String)),
    ready: process.ActorRef(Nil),
  )
}

fn watch_handler(
  state: WatchState,
  message: WatchMessage,
) -> actor.Next(WatchState, WatchMessage) {
  case message {
    Watch(pid) -> {
      let _ = process.monitor(pid)
      process.send(state.ready, Nil)
      actor.continue(state)
    }
    WatcherSawDown(pid, reason) -> {
      process.send(state.report, #(pid, reason))
      actor.continue(state)
    }
    WatcherShutdown -> actor.stop()
  }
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

pub fn assert_all_down_after(
  pids: List(process.Pid),
  action: fn() -> Nil,
) -> Nil {
  assert pids != []
  let report: process.ActorRef(#(process.Pid, String)) = process.new_ref()
  let ready = process.new_ref()
  let subject_ready = process.new_ref()
  let init = fn(subject: process.ActorRef(WatchMessage)) -> Result(
    WatchState,
    String,
  ) {
    process.send(subject_ready, subject)
    Ok(WatchState(report, ready))
  }
  let on_down = fn(
    pid: process.Pid,
    _monitor: process.MonitorRef,
    reason: String,
  ) -> WatchMessage {
    WatcherSawDown(pid, reason)
  }
  let assert Ok(_) = rt.start_child(5000, init, watch_handler, on_down)
  let assert Ok(watcher) = process.receive(subject_ready, 1000)
  list.each(pids, fn(pid) { process.send(watcher, Watch(pid)) })
  list.each(pids, fn(_) {
    let assert Ok(_) = process.receive(ready, 1000)
  })
  action()
  let collected = collect_downs(report, pids, [])
  let all_down =
    list.all(pids, fn(pid) { list.any(collected, fn(pair) { pair.0 == pid }) })
  assert all_down
  process.send(watcher, WatcherShutdown)
  Nil
}

pub fn assert_all_down(pids: List(process.Pid)) -> Nil {
  assert_all_down_after(pids, fn() { Nil })
}
