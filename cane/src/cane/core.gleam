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
  type Value, CoreComponentStartFailed, CoreEnvError, Outcome, Stable,
}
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
}

type Work {
  Idle
  Settling(SettleKind)
  AwaitLookupView(ffi.Subject(LookupReply), Key)
  AwaitLookupValue(ffi.Subject(LookupReply), Key, ComponentId)
}

type CoreState {
  CoreState(
    env: env.Env,
    subject: ffi.Subject(protocol.CoreMessage),
    queue: List(protocol.CoreMessage),
    work: Work,
    errors: List(EnvError),
  )
}

pub opaque type CoreHandle {
  CoreHandle(ffi.Subject(protocol.CoreMessage))
}

pub fn start() {
  let init = fn(subject) { CoreState(env.new(), subject, [], Idle, []) }
  rt.start_with_subject(init, handle_message) |> result.map(CoreHandle)
}

pub fn start_supervised_child(ready: ffi.Subject(CoreHandle)) {
  let init = fn(subject) {
    ffi.send(ready, CoreHandle(subject))
    Ok(CoreState(env.new(), subject, [], Idle, []))
  }
  rt.start_child(call_timeout_ms, init, handle_message)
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
      ffi.send(reply, Ok(Outcome(value: Stable, errors: [])))
      pump(state)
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
          let #(next_env, added) = env.add_component(state.env, schema, handle)
          let work = Settling(Inserting(reply, added))
          schedule(CoreState(..state, env: next_env, work:, errors: []))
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
      schedule(CoreState(..state, env: next_env, work:, errors: []))
    }
  }
}

fn start_lookup(state: CoreState, reply, caller, key) {
  case env.handle(state.env, caller) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(handle) -> {
      component.send(handle, protocol.ResolveKey(key))
      CoreState(..state, work: AwaitLookupView(reply, key), errors: [])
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
        AwaitLookupValue(reply, key, provider) ->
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
      let state = CoreState(..state, env: next_env)
      run_actions(actions)
      case env.is_quiescent(next_env) {
        True -> finish_settling(state, kind)
        False -> state
      }
    }
    _ -> state
  }
}

fn run_actions(actions) {
  list.each(actions, fn(action) {
    case action {
      env.StartComponent(h, v) -> component.send(h, protocol.StartLoad(v))
      env.StopComponent(h) -> component.send(h, protocol.BeginStop)
      env.ContinueUnload(h) -> component.send(h, protocol.ContinueUnload)
      env.ShutdownComponent(h) -> component.send(h, protocol.Stop)
    }
  })
}

fn finish_settling(state: CoreState, kind: SettleKind) {
  let state = CoreState(..state, env: env.quiesce(state.env))
  case kind {
    Inserting(reply, id) -> reply_value(state, reply, id)
    Retiring(reply) -> reply_value(state, reply, Nil)
  }
}

fn reply_value(
  state: CoreState,
  reply: ffi.Subject(Result(Outcome(a), CoreError)),
  value: a,
) {
  ffi.send(reply, Ok(Outcome(value: value, errors: state.errors)))
  pump(CoreState(..state, work: Idle))
}

fn resolved(state: CoreState, provider) {
  case state.work {
    AwaitLookupView(reply, key) ->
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
                  CoreState(..state, work: AwaitLookupValue(reply, key, pid))
                }
              }
          }
      }
    _ -> state
  }
}

fn reply_lookup(state: CoreState, reply, value) {
  ffi.send(reply, Ok(Outcome(value: value, errors: [])))
  pump(CoreState(..state, work: Idle))
}

fn stop_components(state: CoreState) {
  list.each(env.component_ids(state.env), fn(id) {
    case env.handle(state.env, id) {
      Ok(handle) -> component.send(handle, protocol.Stop)
      Error(_) -> Nil
    }
  })
}
