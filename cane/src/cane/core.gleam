//// Core orchestrator actor owning EnvState, registry, claims, dependency
//// resolution, and scheduling; it never stores binding values.

import cane/component
import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{type Value}
import cane/effect.{type ComponentSchema}
import cane/env
import cane/key.{type Key}
import cane/protocol.{
  type CoreError, type EnvError, type EnvState, type Outcome, ComponentCrashed,
  CoreComponentStartFailed, CoreEnvError, Outcome, Stable, UnknownComponent,
  Unstable,
}
import cane/runtime/actor as rt
import cane/runtime/process
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

pub const request_timeout_ms = protocol.request_timeout_ms

type InsertReply =
  Result(Outcome(ComponentId), CoreError)

type RetireReply =
  Result(Outcome(Nil), CoreError)

type LookupReply =
  Result(Outcome(Option(Value)), CoreError)

type SettleKind {
  Inserting(process.ActorRef(InsertReply), ComponentId)
  Retiring(process.ActorRef(RetireReply))
  Background
}

type Work {
  Idle
  Settling(SettleKind)
  AwaitLookupProvider(process.ActorRef(LookupReply), Key, ComponentId)
  AwaitLookupValue(process.ActorRef(LookupReply), Key, ComponentId, ComponentId)
}

type CoreState {
  CoreState(
    env: env.Env,
    subject: process.ActorRef(protocol.CoreMessage),
    factory: factory_supervisor.Supervisor(
      component.StartArgs,
      component.ComponentHandle,
    ),
    factory_pid: process.Pid,
    queue: List(protocol.CoreMessage),
    work: Work,
    errors: List(EnvError),
    monitors: Dict(ComponentId, process.MonitorRef),
  )
}

pub opaque type CoreHandle {
  CoreHandle(process.ActorRef(protocol.CoreMessage))
}

fn init_state(
  subject: process.ActorRef(protocol.CoreMessage),
) -> Result(CoreState, String) {
  let builder =
    factory_supervisor.worker_child(component.start)
    |> factory_supervisor.restart_strategy(supervision.Temporary)
  case factory_supervisor.start(builder) {
    Error(error) ->
      Error("factory supervisor start failed: " <> string.inspect(error))
    Ok(started) ->
      Ok(CoreState(
        env: env.new(),
        subject: subject,
        factory: started.data,
        factory_pid: process.coerce_pid(started.pid),
        queue: [],
        work: Idle,
        errors: [],
        monitors: dict.new(),
      ))
  }
}

pub fn start() -> Result(CoreHandle, actor.StartError) {
  rt.start_with_down_handler(init_state, handle_message, down_to_message)
  |> result.map(CoreHandle)
}

pub fn start_supervised_child(
  ready: process.ActorRef(CoreHandle),
) -> actor.StartResult(Nil) {
  let init = fn(subject: process.ActorRef(protocol.CoreMessage)) -> Result(
    CoreState,
    String,
  ) {
    case init_state(subject) {
      Error(reason) -> Error(reason)
      Ok(state) -> {
        process.send(ready, CoreHandle(subject))
        Ok(state)
      }
    }
  }
  rt.start_child(request_timeout_ms, init, handle_message, down_to_message)
}

fn call(
  core: CoreHandle,
  make: fn(process.ActorRef(reply)) -> protocol.CoreMessage,
) -> reply {
  case core {
    CoreHandle(subject) -> process.call(subject, request_timeout_ms, make)
  }
}

pub fn insert(
  core: CoreHandle,
  parent: Option(ComponentId),
  schema: ComponentSchema,
) -> Result(Outcome(ComponentId), CoreError) {
  call(
    core,
    fn(reply: process.ActorRef(Result(Outcome(ComponentId), CoreError))) -> protocol.CoreMessage {
      protocol.ClientRequestedComponentInsertion(reply, parent, schema)
    },
  )
}

pub fn retire(
  core: CoreHandle,
  id: ComponentId,
) -> Result(Outcome(Nil), CoreError) {
  call(
    core,
    fn(reply: process.ActorRef(Result(Outcome(Nil), CoreError))) -> protocol.CoreMessage {
      protocol.ClientRequestedComponentRetirement(reply, id)
    },
  )
}

/// Replaces `old_id` with `schema` by retiring to quiescence and then
/// inserting to quiescence. The replacement keeps `old_id`'s parent pointer;
/// if that parent disappeared before insert, replacement fails with the
/// parent error instead of inserting the replacement as a root. Dependents of
/// the old provider unload while it retires and reactivate after the new
/// provider becomes active.
pub fn replace(
  core: CoreHandle,
  old_id: ComponentId,
  schema: ComponentSchema,
) -> Result(Outcome(ComponentId), CoreError) {
  case parent_of(core, old_id) {
    Error(error) -> Error(error)
    Ok(parent) ->
      case retire(core, old_id) {
        Error(error) -> Error(error)
        Ok(Outcome(errors: retire_errors, ..)) ->
          case insert(core, parent, schema) {
            Error(error) -> Error(error)
            Ok(Outcome(value: new_id, errors: insert_errors)) ->
              Ok(Outcome(
                value: new_id,
                errors: list.append(retire_errors, insert_errors),
              ))
          }
      }
  }
}

fn parent_of(
  core: CoreHandle,
  id: ComponentId,
) -> Result(Option(ComponentId), CoreError) {
  call(
    core,
    fn(reply: process.ActorRef(Result(Option(ComponentId), CoreError))) -> protocol.CoreMessage {
      protocol.ClientRequestedComponentParent(reply, id)
    },
  )
}

pub fn lookup(
  core: CoreHandle,
  caller: ComponentId,
  key: String,
) -> Result(Outcome(Option(Value)), CoreError) {
  call(
    core,
    fn(reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError))) -> protocol.CoreMessage {
      protocol.ClientRequestedBindingLookup(reply, caller, key)
    },
  )
}

pub fn settle(core: CoreHandle) -> Result(Outcome(EnvState), CoreError) {
  call(
    core,
    fn(reply: process.ActorRef(Result(Outcome(EnvState), CoreError))) -> protocol.CoreMessage {
      protocol.ClientRequestedSettlement(reply)
    },
  )
}

fn handle_message(
  state: CoreState,
  message: protocol.CoreMessage,
) -> actor.Next(CoreState, protocol.CoreMessage) {
  case message {
    protocol.ComponentReportedEvent(event) ->
      actor.continue(event_applied(state, event))
    protocol.ComponentRequestedCurrentDependencyProviders(reply, id) -> {
      // Unresolvable deps are a dependency-provider change, not a core
      // failure: reply with an empty provider map so the component unloads
      // gracefully.
      let current_providers = case
        env.current_dependency_providers(state.env, id)
      {
        Ok(dependency_providers) -> Ok(dependency_providers)
        Error(_) ->
          case env.handle(state.env, id) {
            Ok(_) -> Ok(dict.new())
            Error(_) -> Error(Nil)
          }
      }
      process.send(reply, current_providers)
      actor.continue(state)
    }
    protocol.ComponentRequestedProviderHandle(reply, provider) -> {
      let found = case env.handle(state.env, provider) {
        Ok(handle) -> Ok(handle)
        Error(_) -> Error(Nil)
      }
      process.send(reply, found)
      actor.continue(state)
    }
    protocol.ClientRequestedComponentParent(reply, id) -> {
      let found = case env.parent_of(state.env, id) {
        Ok(parent) -> Ok(parent)
        Error(e) -> Error(CoreEnvError(e))
      }
      process.send(reply, found)
      actor.continue(state)
    }
    protocol.MonitorReportedComponentExit(monitor, reason) ->
      actor.continue(component_down(state, monitor, reason))
    protocol.ComponentReportedProviderUnresponsive(provider) ->
      actor.continue(provider_unresponsive(state, provider))
    protocol.ComponentRequestedChildInstantiation(reply, parent, schema) ->
      actor.continue(instantiate_from_component(state, reply, parent, schema))
    protocol.ComponentRequestedSubtreeRetirement(reply, root) -> {
      let next = env.retire_subtree(state.env, root)
      process.send(reply, Nil)
      actor.continue(kick_settle(CoreState(..state, env: next)))
    }
    _ ->
      actor.continue(pump(
        CoreState(..state, queue: list.append(state.queue, [message])),
      ))
  }
}

fn pump(state: CoreState) -> CoreState {
  case state.work, env.state(state.env), state.queue {
    Idle, Stable, [client, ..rest] ->
      start_client(CoreState(..state, queue: rest), client)
    _, _, _ -> state
  }
}

fn start_client(state: CoreState, client: protocol.CoreMessage) -> CoreState {
  case client {
    protocol.ClientRequestedComponentInsertion(reply, parent, schema) ->
      start_insert(state, reply, parent, schema)
    protocol.ClientRequestedComponentRetirement(reply, id) ->
      start_retire(state, reply, id)
    protocol.ClientRequestedSettlement(reply) -> {
      process.send(reply, Ok(Outcome(value: Stable, errors: state.errors)))
      pump(CoreState(..state, errors: []))
    }
    protocol.ClientRequestedBindingLookup(reply, caller, key) ->
      start_lookup(state, reply, caller, key)
    _ -> state
  }
}

fn fail_client(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(a), CoreError)),
  error: CoreError,
) -> CoreState {
  process.send(reply, Error(error))
  pump(state)
}

fn start_insert(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(ComponentId), CoreError)),
  parent: Option(ComponentId),
  schema: ComponentSchema,
) -> CoreState {
  case env.validate_parent(state.env, parent) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(_) -> {
      let #(env_with_id, id) = env.allocate_id(state.env)
      let state = CoreState(..state, env: env_with_id)
      case launch(state, id, schema, parent) {
        Error(e) -> fail_client(state, reply, e)
        Ok(#(state, handle)) -> {
          let next_env =
            env.insert_component(state.env, id, parent, schema, handle)
          let work = Settling(Inserting(reply, id))
          schedule(CoreState(..state, env: next_env, work: work))
        }
      }
    }
  }
}

fn launch(
  state: CoreState,
  id: ComponentId,
  schema: ComponentSchema,
  parent: Option(ComponentId),
) -> Result(#(CoreState, component.ComponentHandle), CoreError) {
  let parent_pid = case parent {
    None -> Ok(None)
    Some(parent_id) ->
      case env.handle(state.env, parent_id) {
        Ok(handle) -> Ok(Some(process.subject_pid(handle)))
        Error(_) -> Error(CoreEnvError(UnknownComponent(parent_id)))
      }
  }
  case parent_pid {
    Error(e) -> Error(e)
    Ok(parent_pid) -> {
      let args =
        component.StartArgs(
          id: id,
          schema: schema,
          core: state.subject,
          parent: parent_pid,
        )
      case factory_supervisor.start_child(state.factory, args) {
        Error(error) ->
          Error(CoreComponentStartFailed(id, string.inspect(error)))
        Ok(started) -> {
          let handle = started.data
          let monitor = process.monitor(process.subject_pid(handle))
          let monitors = dict.insert(state.monitors, id, monitor)
          Ok(#(CoreState(..state, monitors: monitors), handle))
        }
      }
    }
  }
}

fn instantiate_from_component(
  state: CoreState,
  reply: process.ActorRef(Result(ComponentId, CoreError)),
  parent: ComponentId,
  schema: ComponentSchema,
) -> CoreState {
  case env.validate_instantiate_parent(state.env, parent) {
    Error(e) -> {
      process.send(reply, Error(CoreEnvError(e)))
      state
    }
    Ok(_) -> {
      let #(env_with_id, id) = env.allocate_id(state.env)
      let state = CoreState(..state, env: env_with_id)
      case launch(state, id, schema, Some(parent)) {
        Error(e) -> {
          process.send(reply, Error(e))
          state
        }
        Ok(#(state, handle)) -> {
          let next_env =
            env.insert_component(state.env, id, Some(parent), schema, handle)
          process.send(reply, Ok(id))
          kick_settle(CoreState(..state, env: next_env))
        }
      }
    }
  }
}

fn kick_settle(state: CoreState) -> CoreState {
  case state.work {
    Settling(_) -> schedule(state)
    Idle ->
      case env.state(state.env) {
        Stable -> state
        Unstable -> schedule(CoreState(..state, work: Settling(Background)))
      }
    _ -> state
  }
}

fn start_retire(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(Nil), CoreError)),
  id: ComponentId,
) -> CoreState {
  case env.mark_retired(state.env, id) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(next_env) -> {
      let work = Settling(Retiring(reply))
      schedule(CoreState(..state, env: next_env, work:))
    }
  }
}

fn start_lookup(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError)),
  caller: ComponentId,
  key: Key,
) -> CoreState {
  case env.handle(state.env, caller) {
    Error(e) -> fail_client(state, reply, CoreEnvError(e))
    Ok(handle) -> {
      component.send(handle, protocol.CoreRequestedKeyResolution(key))
      CoreState(..state, work: AwaitLookupProvider(reply, key, caller))
    }
  }
}

fn event_applied(
  state: CoreState,
  event: protocol.ComponentEvent,
) -> CoreState {
  case event {
    protocol.ComponentWaitedForCustomResult(id) ->
      schedule(CoreState(..state, env: env.loading_ack(state.env, id)))
    protocol.ComponentEnteredActiveState(id, keys) ->
      kick_settle(CoreState(..state, env: env.activate(state.env, id, keys)))
    protocol.ComponentEnteredUnloadingState(id, errors, blocked) -> {
      let next = env.enter_unloading(state.env, id, blocked)
      let errors = list.append(state.errors, errors)
      kick_settle(CoreState(..state, env: next, errors: errors))
    }
    protocol.ComponentEnteredInactiveState(id, errors) -> {
      let next = env.became_inactive(state.env, id)
      let errors = list.append(state.errors, errors)
      kick_settle(CoreState(..state, env: next, errors: errors))
    }
    protocol.ComponentResolvedDependencyKey(provider) ->
      resolved(state, provider)
    protocol.ComponentReturnedBindingValue(value) ->
      case state.work {
        AwaitLookupValue(reply, key, caller, provider) ->
          case published_for(state, caller, key, provider) {
            True -> reply_lookup(state, reply, value)
            False -> reply_lookup(state, reply, None)
          }
        _ -> state
      }
  }
}

fn schedule(state: CoreState) -> CoreState {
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

fn run_actions(state: CoreState, actions: List(env.Action)) -> CoreState {
  list.fold(
    actions,
    state,
    fn(state: CoreState, action: env.Action) -> CoreState {
      case action {
        env.StartComponent(h, dependency_providers, dependency_refs) -> {
          component.send(
            h,
            protocol.CoreRequestedComponentLoad(
              dependency_providers,
              dependency_refs,
            ),
          )
          state
        }
        env.UpdateDependencyProviders(h, dependency_providers, dependency_refs) -> {
          component.send(
            h,
            protocol.CoreRequestedDependencyProvidersUpdate(
              dependency_providers,
              dependency_refs,
            ),
          )
          state
        }
        env.StopComponent(h) -> {
          component.send(h, protocol.CoreRequestedComponentStop)
          state
        }
        env.ContinueUnload(h) -> {
          component.send(h, protocol.CoreGrantedUnloadContinuation)
          state
        }
        env.ShutdownComponent(id, h) -> {
          case dict.get(state.monitors, id) {
            Ok(ref) -> process.demonitor(ref)
            Error(_) -> Nil
          }
          component.send(h, protocol.CoreRequestedComponentTermination)
          CoreState(..state, monitors: dict.delete(state.monitors, id))
        }
      }
    },
  )
}

fn finish_settling(state: CoreState, kind: SettleKind) -> CoreState {
  let state = CoreState(..state, env: env.quiesce(state.env))
  case kind {
    Inserting(reply, id) -> reply_value(state, reply, id)
    Retiring(reply) -> reply_value(state, reply, Nil)
    Background -> pump(CoreState(..state, work: Idle))
  }
}

fn reply_value(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(a), CoreError)),
  value: a,
) -> CoreState {
  process.send(reply, Ok(Outcome(value: value, errors: state.errors)))
  pump(CoreState(..state, work: Idle, errors: []))
}

fn resolved(state: CoreState, provider: Option(ComponentId)) -> CoreState {
  case state.work {
    AwaitLookupProvider(reply, key, caller) ->
      case provider {
        None -> reply_lookup(state, reply, None)
        Some(pid) ->
          case published_for(state, caller, key, pid) {
            False -> reply_lookup(state, reply, None)
            True ->
              case env.handle(state.env, pid) {
                Error(_) -> reply_lookup(state, reply, None)
                Ok(handle) -> {
                  component.send(handle, protocol.CoreRequestedBindingRead(key))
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

fn published_for(
  state: CoreState,
  caller: ComponentId,
  key: Key,
  provider: ComponentId,
) -> Bool {
  case env.component_namespace(state.env, caller) {
    Ok(namespace) ->
      env.is_published_provider_in(state.env, namespace, key, provider)
    Error(_) -> False
  }
}

fn reply_lookup(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError)),
  value: Option(Value),
) -> CoreState {
  process.send(reply, Ok(Outcome(value: value, errors: state.errors)))
  let state = CoreState(..state, work: Idle, errors: [])
  case env.state(state.env) {
    Stable -> pump(state)
    _ -> schedule(CoreState(..state, work: Settling(Background)))
  }
}

fn down_to_message(
  _pid: process.Pid,
  monitor: process.MonitorRef,
  reason: String,
) -> protocol.CoreMessage {
  protocol.MonitorReportedComponentExit(monitor, reason)
}

fn provider_unresponsive(state: CoreState, provider: ComponentId) -> CoreState {
  case dict.get(state.monitors, provider) {
    Error(_) -> state
    Ok(_) ->
      case env.handle(state.env, provider) {
        Error(_) -> state
        Ok(handle) -> {
          process.kill(process.subject_pid(handle))
          state
        }
      }
  }
}

fn component_down(
  state: CoreState,
  monitor: process.MonitorRef,
  reason: String,
) -> CoreState {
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
            AwaitLookupProvider(reply, _, caller) ->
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

fn invalidate_lookup(
  state: CoreState,
  reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError)),
  errors: List(EnvError),
) -> CoreState {
  process.send(reply, Ok(Outcome(value: None, errors: errors)))
  CoreState(..state, work: Idle, errors: [])
}

fn monitor_owner(
  monitors: Dict(ComponentId, process.MonitorRef),
  monitor: process.MonitorRef,
) -> Result(ComponentId, Nil) {
  dict.to_list(monitors)
  |> list.find(fn(pair: #(ComponentId, process.MonitorRef)) -> Bool {
    pair.1 == monitor
  })
  |> result.map(fn(pair: #(ComponentId, process.MonitorRef)) -> ComponentId {
    pair.0
  })
}
