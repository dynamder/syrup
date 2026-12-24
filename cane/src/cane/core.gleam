//// Core orchestrator actor owning EnvState, registry, claims, dependency
//// resolution, and scheduling; it never stores binding values.

import cane/component
import cane/effect.{type ComponentSchema}
import cane/env
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/ffi
import cane/types.{
  type ComponentId, type CoreError, type EnvError, type Key, type Outcome,
  type Value, ComponentCrashed, CoreComponentStartFailed, CoreEnvError, Outcome,
  Stable,
}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

pub const call_timeout_ms = protocol.call_timeout_ms

type InsertReply =
  Result(Outcome(ComponentId), CoreError)

type RetireReply =
  Result(Outcome(Nil), CoreError)

type LookupReply =
  Result(Outcome(Option(Value)), CoreError)

type SettleKind {
  Inserting(ffi.Subject(InsertReply), ComponentId)
  Retiring(ffi.Subject(RetireReply))
  Background
}

type Work {
  Idle
  Settling(SettleKind)
  AwaitLookupView(ffi.Subject(LookupReply), Key, ComponentId)
  AwaitLookupValue(ffi.Subject(LookupReply), Key, ComponentId, ComponentId)
}

type CoreState {
  CoreState(
    env: env.Env,
    subject: ffi.Subject(protocol.CoreMessage),
    queue: List(protocol.CoreMessage),
    work: Work,
    errors: List(EnvError),
    monitors: Dict(ComponentId, ffi.MonitorRef),
  )
}

pub opaque type CoreHandle {
  CoreHandle(ffi.Subject(protocol.CoreMessage))
}

pub fn start() {
  let init = fn(subject) {
    CoreState(env.new(), subject, [], Idle, [], dict.new())
  }
  rt.start_with_down(init, handle_message, down_to_message)
  |> result.map(CoreHandle)
}

pub fn start_supervised_child(ready: ffi.Subject(CoreHandle)) {
  let init = fn(subject) {
    ffi.send(ready, CoreHandle(subject))
    Ok(CoreState(env.new(), subject, [], Idle, [], dict.new()))
  }
  rt.start_child(call_timeout_ms, init, handle_message, down_to_message)
}

fn call(core: CoreHandle, make) {
  case core {
    CoreHandle(subject) -> ffi.call(subject, call_timeout_ms, make)
  }
}

pub fn insert(core: CoreHandle, parent: Option(Int), schema: ComponentSchema) {
  call(core, fn(reply) { protocol.Insert(reply, parent, schema) })
}

pub fn retire(core: CoreHandle, id: Int) {
  call(core, fn(reply) { protocol.Retire(reply, id) })
}

pub fn lookup(core: CoreHandle, caller: Int, key: String) {
  call(core, fn(reply) { protocol.Lookup(reply, caller, key) })
}

pub fn settle(core: CoreHandle) {
  call(core, fn(reply) { protocol.Settle(reply) })
}

fn handle_message(state: CoreState, message: protocol.CoreMessage) {
  case message {
    protocol.FromComponent(event) -> actor.continue(event_applied(state, event))
    protocol.CheckView(reply, id) -> {
      ffi.send(reply, env.target_view(state.env, id))
      actor.continue(state)
    }
    protocol.GetProviderHandle(reply, provider) -> {
      let found = case env.handle(state.env, provider) {
        Ok(handle) -> Ok(handle)
        Error(_) -> Error(Nil)
      }
      ffi.send(reply, found)
      actor.continue(state)
    }
    protocol.ComponentDown(monitor, reason) ->
      actor.continue(component_down(state, monitor, reason))
    protocol.ProviderUnresponsive(provider) ->
      actor.continue(provider_unresponsive(state, provider))
    protocol.Shutdown -> {
      stop_components(state)
      actor.stop()
    }
    _ ->
      actor.continue(pump(
        CoreState(..state, queue: list.append(state.queue, [message])),
      ))
  }
}

fn pump(state: CoreState) {
  case state.work, env.state(state.env), state.queue {
    Idle, Stable, [client, ..rest] ->
      start_client(CoreState(..state, queue: rest), client)
    _, _, _ -> state
  }
}

fn start_client(state: CoreState, client) {
  case client {
    protocol.Insert(reply, parent, schema) ->
      start_insert(state, reply, parent, schema)
    protocol.Retire(reply, id) -> start_retire(state, reply, id)
    protocol.Settle(reply) -> {
      ffi.send(reply, Ok(Outcome(value: Stable, errors: state.errors)))
      pump(CoreState(..state, errors: []))
    }
    protocol.Lookup(reply, caller, key) ->
      start_lookup(state, reply, caller, key)
    _ -> state
  }
}

fn fail_client(
  state: CoreState,
  reply: ffi.Subject(Result(Outcome(a), CoreError)),
  error: CoreError,
) {
  ffi.send(reply, Error(error))
  pump(state)
}

fn start_insert(state: CoreState, reply, parent, schema) {
  case env.validate_parent(state.env, parent) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(_) -> {
      let id = env.next_id(state.env)
      case component.start(id, schema, state.subject) {
        Error(e) ->
          fail_client(
            state,
            reply,
            CoreComponentStartFailed(id, string.inspect(e)),
          )
        Ok(handle) -> {
          let pid = ffi.subject_pid(handle)
          ffi.unlink(pid)
          let monitor = ffi.monitor(pid)
          let monitors = dict.insert(state.monitors, id, monitor)
          let #(next_env, added) = env.add_component(state.env, schema, handle)
          let work = Settling(Inserting(reply, added))
          schedule(CoreState(..state, env: next_env, work:, monitors:))
        }
      }
    }
  }
}

fn start_retire(state: CoreState, reply, id) {
  case env.mark_retired(state.env, id) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(next_env) -> {
      let work = Settling(Retiring(reply))
      schedule(CoreState(..state, env: next_env, work:))
    }
  }
}

fn start_lookup(state: CoreState, reply, caller, key) {
  case env.handle(state.env, caller) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(handle) -> {
      component.send(handle, protocol.ResolveKey(key))
      CoreState(..state, work: AwaitLookupView(reply, key, caller))
    }
  }
}

fn event_applied(state: CoreState, event: protocol.ComponentEvent) {
  case event {
    protocol.LoadWaiting(id) ->
      schedule(CoreState(..state, env: env.loading_ack(state.env, id)))
    protocol.BecameActive(id, keys) ->
      schedule(CoreState(..state, env: env.activate(state.env, id, keys)))
    protocol.EnteredUnloading(id, errors, blocked) -> {
      let next = env.enter_unloading(state.env, id, blocked)
      let errors = list.append(state.errors, errors)
      schedule(CoreState(..state, env: next, errors: errors))
    }
    protocol.BecameInactive(id, errors) -> {
      let next = env.became_inactive(state.env, id)
      let errors = list.append(state.errors, errors)
      schedule(CoreState(..state, env: next, errors: errors))
    }
    protocol.ResolvedKey(provider) -> resolved(state, provider)
    protocol.BindingValue(value) ->
      case state.work {
        AwaitLookupValue(reply, key, _, provider) ->
          case env.is_published_provider(state.env, key, provider) {
            True -> reply_lookup(state, reply, value)
            False -> reply_lookup(state, reply, None)
          }
        _ -> state
      }
  }
}

fn schedule(state: CoreState) {
  case state.work {
    Settling(kind) -> {
      let #(next_env, actions) = env.plan(state.env)
      let state = run_actions(CoreState(..state, env: next_env), actions)
      case env.is_quiescent(next_env) {
        True -> finish_settling(state, kind)
        False -> state
      }
    }
    _ -> state
  }
}

fn run_actions(state: CoreState, actions) {
  list.fold(actions, state, fn(state, action) {
    case action {
      env.StartComponent(h, v) -> {
        component.send(h, protocol.StartLoad(v))
        state
      }
      env.StopComponent(h) -> {
        component.send(h, protocol.BeginStop)
        state
      }
      env.ContinueUnload(h) -> {
        component.send(h, protocol.ContinueUnload)
        state
      }
      env.ShutdownComponent(id, h) -> {
        case dict.get(state.monitors, id) {
          Ok(ref) -> ffi.demonitor(ref)
          Error(_) -> Nil
        }
        component.send(h, protocol.Stop)
        CoreState(..state, monitors: dict.delete(state.monitors, id))
      }
    }
  })
}

fn finish_settling(state: CoreState, kind: SettleKind) {
  let state = CoreState(..state, env: env.quiesce(state.env))
  case kind {
    Inserting(reply, id) -> reply_value(state, reply, id)
    Retiring(reply) -> reply_value(state, reply, Nil)
    Background -> pump(CoreState(..state, work: Idle))
  }
}

fn reply_value(
  state: CoreState,
  reply: ffi.Subject(Result(Outcome(a), CoreError)),
  value: a,
) {
  ffi.send(reply, Ok(Outcome(value: value, errors: state.errors)))
  pump(CoreState(..state, work: Idle, errors: []))
}

fn resolved(state: CoreState, provider) {
  case state.work {
    AwaitLookupView(reply, key, caller) ->
      case provider {
        None -> reply_lookup(state, reply, None)
        Some(pid) ->
          case env.is_published_provider(state.env, key, pid) {
            False -> reply_lookup(state, reply, None)
            True ->
              case env.handle(state.env, pid) {
                Error(_) -> reply_lookup(state, reply, None)
                Ok(handle) -> {
                  component.send(handle, protocol.ReadBinding(key))
                  CoreState(
                    ..state,
                    work: AwaitLookupValue(reply, key, caller, pid),
                  )
                }
              }
          }
      }
    _ -> state
  }
}

fn reply_lookup(state: CoreState, reply, value) {
  ffi.send(reply, Ok(Outcome(value: value, errors: state.errors)))
  let state = CoreState(..state, work: Idle, errors: [])
  case env.state(state.env) {
    Stable -> pump(state)
    _ -> schedule(CoreState(..state, work: Settling(Background)))
  }
}

fn down_to_message(_pid, monitor, reason) {
  protocol.ComponentDown(monitor, reason)
}

fn provider_unresponsive(state: CoreState, provider: ComponentId) {
  case dict.get(state.monitors, provider) {
    Error(_) -> state
    Ok(_) ->
      case env.handle(state.env, provider) {
        Error(_) -> state
        Ok(handle) -> {
          ffi.kill_process(ffi.subject_pid(handle))
          state
        }
      }
  }
}

fn component_down(state: CoreState, monitor, reason) {
  case monitor_owner(state.monitors, monitor) {
    Error(_) -> state
    Ok(id) -> {
      let state = CoreState(..state, monitors: dict.delete(state.monitors, id))
      case env.component_crashed(state.env, id) {
        Error(_) -> state
        Ok(next_env) -> {
          let errors = list.append(state.errors, [ComponentCrashed(id, reason)])
          let state = CoreState(..state, env: next_env, errors: errors)
          let state = case state.work {
            AwaitLookupView(reply, _, caller) ->
              case env.lookup_touched(id, caller, None) {
                True -> invalidate_lookup(state, reply, errors)
                False -> state
              }
            AwaitLookupValue(reply, _, caller, provider) ->
              case env.lookup_touched(id, caller, Some(provider)) {
                True -> invalidate_lookup(state, reply, errors)
                False -> state
              }
            _ -> state
          }
          let state = case state.work {
            Idle -> CoreState(..state, work: Settling(Background))
            _ -> state
          }
          schedule(state)
        }
      }
    }
  }
}

fn invalidate_lookup(state: CoreState, reply, errors) {
  ffi.send(reply, Ok(Outcome(value: None, errors: errors)))
  CoreState(..state, work: Idle, errors: [])
}

fn monitor_owner(
  monitors: Dict(ComponentId, ffi.MonitorRef),
  monitor: ffi.MonitorRef,
) {
  dict.to_list(monitors)
  |> list.find(fn(pair) { pair.1 == monitor })
  |> result.map(fn(pair) { pair.0 })
}

fn stop_components(state: CoreState) {
  list.each(env.component_ids(state.env), fn(id) {
    case env.handle(state.env, id) {
      Ok(handle) -> component.send(handle, protocol.Stop)
      Error(_) -> Nil
    }
  })
}
