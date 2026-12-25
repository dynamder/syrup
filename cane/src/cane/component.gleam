//// Component actor owning lifecycle phase, effect iterator, own bindings,
//// undo stack, and dependency providers. Core coordinates it through async
//// messages.

import cane/effect as eff
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import cane/step_result as sr
import cane/types.{
  type ComponentId, type CoreError, type EnvError, type Key,
  type OperationHandler, type Value, CoreComponentStartFailed, CoreEnvError,
  CoreUnavailable, CustomFailed, DuplicateProvide, InstantiateFailed,
  OperateFailed, OperateProviderMissing, UndeclaredProvide, UndoFailed,
  UndoProviderMissing,
}
import cane/undo
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string

pub type ComponentHandle =
  process.ActorRef(protocol.ComponentMessage)

type Phase {
  Inactive
  Loading(eff.Effect, sr.StepResult)
  Active
  Unloading
}

type ActorState {
  ActorState(
    id: ComponentId,
    schema: eff.ComponentSchema,
    core: process.ActorRef(protocol.CoreMessage),
    subject: process.ActorRef(protocol.ComponentMessage),
    stopping: Bool,
    own_bindings: Dict(Key, Value),
    dependency_providers: Dict(Key, ComponentId),
    undo: List(undo.Undo),
    phase: Phase,
  )
}

pub type StartArgs {
  StartArgs(
    id: ComponentId,
    schema: eff.ComponentSchema,
    core: process.ActorRef(protocol.CoreMessage),
    parent: Option(process.Pid),
  )
}

/// Starts a component actor under the factory supervisor. When `parent` is
/// present the actor is linked to the parent process: abnormal exits propagate
/// in both directions along the link, while graceful `normal` exits do not.
pub fn start(args: StartArgs) -> actor.StartResult(ComponentHandle) {
  let StartArgs(id:, schema:, core:, parent:) = args
  let init = fn(subject: process.ActorRef(protocol.ComponentMessage)) -> ActorState {
    ActorState(
      id: id,
      schema: schema,
      core: core,
      subject: subject,
      stopping: False,
      own_bindings: dict.new(),
      dependency_providers: dict.new(),
      undo: [],
      phase: Inactive,
    )
  }
  rt.start_and_link_to(init, handle_message, parent)
}

pub fn send(
  handle: ComponentHandle,
  message: protocol.ComponentMessage,
) -> Nil {
  process.send(handle, message)
}

fn handle_message(
  state: ActorState,
  message: protocol.ComponentMessage,
) -> actor.Next(ActorState, protocol.ComponentMessage) {
  case message {
    protocol.StartLoad(dependency_providers) -> {
      let effect = state.schema.effect()
      let state = ActorState(..state, stopping: False, undo: [])
      let state =
        ActorState(
          ..state,
          dependency_providers: dependency_providers,
          phase: Loading(effect, sr.Nothing),
        )
      actor.continue(run_loading(state))
    }
    protocol.BeginStop -> actor.continue(request_stop(state))
    protocol.ContinueUnload -> actor.continue(unload_all(state))
    protocol.ResolveKey(key) -> {
      emit(state, protocol.ResolvedKey(provider_for_key(state, key)))
      actor.continue(state)
    }
    protocol.ReadBinding(key) -> {
      let value = case dict.get(state.own_bindings, key) {
        Ok(found) -> Some(found)
        Error(_) -> None
      }
      emit(state, protocol.BindingValue(value))
      actor.continue(state)
    }
    protocol.Operate(reply, key, op, arg) -> {
      let #(state, result) = provider_operate(state, key, op, arg)
      process.send(reply, result)
      actor.continue(state)
    }
    protocol.RestoreBinding(reply, key, previous) ->
      restore_binding(state, reply, key, previous)
    protocol.CustomFinished(result) ->
      actor.continue(custom_done(state, result))
    protocol.Stop -> actor.stop()
  }
}

fn run_loading(state: ActorState) -> ActorState {
  case state.phase {
    Loading(effect, input) ->
      case state.stopping {
        True -> unload(state, [], False)
        False ->
          case check_dependency_providers(state) {
            Error(reason) ->
              unload(state, [CoreUnavailable(state.id, reason)], True)
            Ok(False) -> unload(state, [], False)
            Ok(True) ->
              case eff.step(effect, input) {
                #(eff.Next(step), next) -> apply_step(state, step, next)
                #(eff.Done, _) -> activate(state)
                #(eff.Abort, _) -> unload(state, [], True)
              }
          }
      }
    _ -> state
  }
}

fn check_dependency_providers(state: ActorState) -> Result(Bool, String) {
  case
    process.safe_call(
      state.core,
      protocol.call_timeout_ms,
      fn(reply: process.ActorRef(Result(Dict(Key, ComponentId), Nil))) -> protocol.CoreMessage {
        protocol.CheckView(reply, state.id)
      },
    )
  {
    Ok(Ok(target)) -> Ok(target == state.dependency_providers)
    Ok(Error(_)) -> Error("view unavailable")
    Error(reason) -> Error(reason)
  }
}

fn apply_step(
  state: ActorState,
  step: eff.Step,
  next: eff.Effect,
) -> ActorState {
  case step {
    eff.Provide(key, value) -> provide(state, key, value, next)
    eff.Operate(key, op, arg) -> operate(state, key, op, arg, next)
    eff.Custom(run) -> start_custom(state, run, next)
    eff.Instantiate(schema) -> instantiate(state, schema, next)
  }
}

fn instantiate(
  state: ActorState,
  schema: eff.ComponentSchema,
  next: eff.Effect,
) -> ActorState {
  case
    process.safe_call(
      state.core,
      protocol.call_timeout_ms,
      fn(reply: process.ActorRef(Result(ComponentId, CoreError))) -> protocol.CoreMessage {
        protocol.Instantiate(reply, state.id, schema)
      },
    )
  {
    Ok(Ok(child)) -> {
      let item = undo.RetireChild(child)
      let state = ActorState(..state, undo: [item, ..state.undo])
      run_loading(
        ActorState(..state, phase: Loading(next, sr.Component(child))),
      )
    }
    Ok(Error(error)) ->
      unload(state, [instantiate_error(state.id, error)], True)
    Error(reason) -> unload(state, [CoreUnavailable(state.id, reason)], True)
  }
}

fn instantiate_error(component: ComponentId, error: CoreError) -> EnvError {
  case error {
    CoreEnvError(error) -> error
    CoreComponentStartFailed(child, reason) ->
      InstantiateFailed(component, Some(child), reason)
  }
}

fn provide(
  state: ActorState,
  key: Key,
  value: Value,
  next: eff.Effect,
) -> ActorState {
  case list.contains(state.schema.provides, key) {
    False -> unload(state, [UndeclaredProvide(state.id, key)], True)
    True ->
      case dict.has_key(state.own_bindings, key) {
        True -> unload(state, [DuplicateProvide(state.id, key)], True)
        False -> {
          let item = undo.RemoveOwnBinding(state.id, key)
          let state =
            ActorState(
              ..state,
              own_bindings: dict.insert(state.own_bindings, key, value),
            )
          let state = ActorState(..state, undo: [item, ..state.undo])
          let state = ActorState(..state, phase: Loading(next, sr.Nothing))
          run_loading(state)
        }
      }
  }
}

fn operate(
  state: ActorState,
  key: Key,
  op: String,
  arg: Dynamic,
  next: eff.Effect,
) -> ActorState {
  case dict.get(state.dependency_providers, key) {
    Ok(provider) ->
      case provider != state.id {
        True -> foreign_operate(state, provider, key, op, arg, next)
        False -> operate_own_or_missing(state, key, op, arg, next)
      }
    Error(_) -> operate_own_or_missing(state, key, op, arg, next)
  }
}

fn operate_own_or_missing(
  state: ActorState,
  key: Key,
  op: String,
  arg: Dynamic,
  next: eff.Effect,
) -> ActorState {
  case list.contains(state.schema.provides, key) {
    True -> own_operate(state, key, op, arg, next)
    False -> unload(state, [OperateProviderMissing(state.id, key)], True)
  }
}

fn own_operate(
  state: ActorState,
  key: Key,
  op: String,
  arg: Dynamic,
  next: eff.Effect,
) -> ActorState {
  case invoke_operation(state, key, op, arg) {
    Error(reason) -> unload(state, [OperateFailed(state.id, key, reason)], True)
    Ok(#(bindings, previous, outcome)) -> {
      let item = undo.RestoreProviderValue(state.id, key, previous)
      let state =
        ActorState(..state, own_bindings: bindings, undo: [item, ..state.undo])
      run_loading(ActorState(..state, phase: Loading(next, sr.Value(outcome))))
    }
  }
}

fn foreign_operate(
  state: ActorState,
  provider: ComponentId,
  key: Key,
  op: String,
  arg: Dynamic,
  next: eff.Effect,
) -> ActorState {
  case provider_handle(state.core, provider) {
    Error(reason) -> unload(state, [OperateFailed(state.id, key, reason)], True)
    Ok(Error(_)) -> unload(state, [OperateProviderMissing(state.id, key)], True)
    Ok(Ok(handle)) -> {
      case
        process.safe_call(
          handle,
          protocol.operate_timeout_ms,
          fn(reply: process.ActorRef(protocol.OperateResult)) -> protocol.ComponentMessage {
            protocol.Operate(reply, key, op, arg)
          },
        )
      {
        Ok(Ok(#(previous, outcome))) -> {
          let item = undo.RestoreProviderValue(provider, key, previous)
          let state = ActorState(..state, undo: [item, ..state.undo])
          run_loading(
            ActorState(..state, phase: Loading(next, sr.Value(outcome))),
          )
        }
        Ok(Error(reason)) ->
          unload(state, [OperateFailed(state.id, key, reason)], True)
        Error(reason) -> {
          case reason == protocol.timeout_reason {
            True ->
              process.send(state.core, protocol.ProviderUnresponsive(provider))
            False -> Nil
          }
          unload(state, [OperateFailed(state.id, key, reason)], True)
        }
      }
    }
  }
}

fn invoke_operation(
  state: ActorState,
  key: Key,
  op: String,
  arg: Dynamic,
) -> Result(#(Dict(Key, Value), Option(Value), Value), String) {
  invoke_handler(state.own_bindings, state.schema.operations, key, op, arg)
}

fn invoke_handler(
  bindings: Dict(Key, Value),
  operations: Dict(Key, Dict(String, OperationHandler)),
  key: Key,
  op: String,
  arg: Dynamic,
) -> Result(#(Dict(Key, Value), Option(Value), Value), String) {
  case dict.get(operations, key) {
    Error(_) -> Error("operation handler missing")
    Ok(key_operations) ->
      case dict.get(key_operations, op) {
        Error(_) -> Error("operation handler missing")
        Ok(handler) ->
          case dict.get(bindings, key) {
            Error(_) -> Error("binding missing")
            Ok(current) ->
              case handler(arg, Some(current)) {
                Error(reason) -> Error(reason)
                Ok(#(new_value, outcome)) ->
                  Ok(#(
                    dict.insert(bindings, key, new_value),
                    Some(current),
                    outcome,
                  ))
              }
          }
      }
  }
}

fn provider_operate(
  state: ActorState,
  key: Key,
  op: String,
  arg: Dynamic,
) -> #(ActorState, protocol.OperateResult) {
  case state.phase {
    Active ->
      case
        invoke_handler(
          state.own_bindings,
          state.schema.operations,
          key,
          op,
          arg,
        )
      {
        Error(reason) -> #(state, Error(reason))
        Ok(#(bindings, previous, outcome)) -> #(
          ActorState(..state, own_bindings: bindings),
          Ok(#(previous, outcome)),
        )
      }
    _ -> #(state, Error("provider not active"))
  }
}

fn restore_binding(
  state: ActorState,
  reply: process.ActorRef(Result(Nil, String)),
  key: Key,
  previous: Option(Value),
) -> actor.Next(ActorState, protocol.ComponentMessage) {
  case state.phase {
    Active -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        ActorState(
          ..state,
          own_bindings: restore(state.own_bindings, key, previous),
        ),
      )
    }
    Unloading -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        ActorState(
          ..state,
          own_bindings: restore(state.own_bindings, key, previous),
        ),
      )
    }
    _ -> {
      process.send(reply, Error("provider not available"))
      actor.continue(state)
    }
  }
}

fn provider_handle(
  core: process.ActorRef(protocol.CoreMessage),
  provider: ComponentId,
) -> Result(Result(process.ActorRef(protocol.ComponentMessage), Nil), String) {
  process.safe_call(
    core,
    protocol.call_timeout_ms,
    fn(
      reply: process.ActorRef(
        Result(process.ActorRef(protocol.ComponentMessage), Nil),
      ),
    ) -> protocol.CoreMessage {
      protocol.GetProviderHandle(reply, provider)
    },
  )
}

fn restore_binding_on_provider(
  state: ActorState,
  provider: ComponentId,
  key: Key,
  previous: Option(Value),
) -> #(ActorState, List(EnvError)) {
  case provider_handle(state.core, provider) {
    Error(reason) -> #(state, [
      UndoFailed(state.id, "provider lookup failed: " <> reason),
    ])
    Ok(Error(_)) -> #(state, [UndoProviderMissing(provider, key)])
    Ok(Ok(handle)) ->
      case
        process.safe_call(
          handle,
          protocol.operate_timeout_ms,
          fn(reply: process.ActorRef(Result(Nil, String))) -> protocol.ComponentMessage {
            protocol.RestoreBinding(reply, key, previous)
          },
        )
      {
        Ok(Ok(_)) -> #(state, [])
        Ok(Error(reason)) -> #(state, [UndoFailed(state.id, reason)])
        Error(reason) -> {
          case reason == protocol.timeout_reason {
            True -> #(state, [UndoFailed(state.id, "provider restore timeout")])
            False -> #(state, [
              UndoFailed(state.id, "provider down: " <> reason),
            ])
          }
        }
      }
  }
}

fn start_custom(
  state: ActorState,
  run: eff.Custom,
  next: eff.Effect,
) -> ActorState {
  let state = ActorState(..state, phase: Loading(next, sr.Nothing))
  let subject = state.subject
  process.spawn_custom(run, fn(result: types.CustomResult) -> Nil {
    process.send(subject, protocol.CustomFinished(result))
  })
  emit(state, protocol.LoadWaiting(state.id))
  state
}

fn custom_done(state: ActorState, result: types.CustomResult) -> ActorState {
  case state.phase {
    Loading(effect, _) -> {
      let #(outcome, registered) = case result {
        Ok(#(value, undos)) -> #(Ok(value), undos)
        Error(#(reason, undos)) -> #(Error(reason), undos)
      }
      let items = list.map(registered, undo.Custom)
      let stack =
        list.fold(
          items,
          state.undo,
          fn(acc: List(undo.Undo), item: undo.Undo) -> List(undo.Undo) {
            [item, ..acc]
          },
        )
      let state = ActorState(..state, undo: stack)
      case outcome {
        Ok(value) ->
          run_loading(
            ActorState(..state, phase: Loading(effect, sr.Custom(value))),
          )
        Error(reason) -> unload(state, [CustomFailed(state.id, reason)], True)
      }
    }
    _ -> state
  }
}

fn unload(
  state: ActorState,
  errors: List(EnvError),
  blocked: Bool,
) -> ActorState {
  let state = ActorState(..state, phase: Unloading)
  emit(state, protocol.EnteredUnloading(state.id, errors, blocked))
  state
}

fn activate(state: ActorState) -> ActorState {
  let keys = dict.keys(state.own_bindings) |> list.sort(string.compare)
  let state = ActorState(..state, phase: Active)
  emit(state, protocol.BecameActive(state.id, keys))
  state
}

fn request_stop(state: ActorState) -> ActorState {
  case state.phase {
    Active -> unload(state, [], False)
    _ -> ActorState(..state, stopping: True)
  }
}

fn unload_all(state: ActorState) -> ActorState {
  case state.phase {
    Unloading -> {
      let #(state, errors) = drain(state, state.undo, [])
      let state = ActorState(..state, phase: Inactive, undo: [])
      let state = ActorState(..state, dependency_providers: dict.new())
      emit(state, protocol.BecameInactive(state.id, errors))
      state
    }
    _ -> state
  }
}

fn drain(
  state: ActorState,
  stack: List(undo.Undo),
  errors: List(EnvError),
) -> #(ActorState, List(EnvError)) {
  case stack {
    [] -> #(state, errors)
    [item, ..rest] -> {
      let #(state, more) = apply_undo(state, item)
      drain(state, rest, list.append(errors, more))
    }
  }
}

fn apply_undo(
  state: ActorState,
  item: undo.Undo,
) -> #(ActorState, List(EnvError)) {
  case item {
    undo.RemoveOwnBinding(component, key) ->
      case component == state.id {
        True -> #(
          ActorState(
            ..state,
            own_bindings: dict.delete(state.own_bindings, key),
          ),
          [],
        )
        False -> #(state, [UndoFailed(state.id, "foreign binding")])
      }
    undo.RestoreProviderValue(provider, key, previous) ->
      case provider == state.id {
        True -> #(
          ActorState(
            ..state,
            own_bindings: restore(state.own_bindings, key, previous),
          ),
          [],
        )
        False -> restore_binding_on_provider(state, provider, key, previous)
      }
    undo.RetireChild(root) -> {
      case
        process.safe_call(
          state.core,
          protocol.call_timeout_ms,
          fn(reply: process.ActorRef(Nil)) -> protocol.CoreMessage {
            protocol.RetireSubtree(reply, root)
          },
        )
      {
        Ok(_) -> #(state, [])
        Error(reason) -> #(state, [CoreUnavailable(state.id, reason)])
      }
    }
    undo.Custom(run) ->
      case process.guard(run) {
        Ok(_) -> #(state, [])
        Error(reason) -> #(state, [UndoFailed(state.id, reason)])
      }
  }
}

fn restore(
  bindings: Dict(Key, Value),
  key: Key,
  previous: Option(Value),
) -> Dict(Key, Value) {
  case previous {
    Some(value) -> dict.insert(bindings, key, value)
    None -> dict.delete(bindings, key)
  }
}

fn provider_for_key(state: ActorState, key: Key) -> Option(ComponentId) {
  case dict.get(state.dependency_providers, key) {
    Ok(provider) -> Some(provider)
    Error(_) ->
      case state.phase, list.contains(state.schema.provides, key) {
        Active, True -> Some(state.id)
        _, _ -> None
      }
  }
}

fn emit(state: ActorState, event: protocol.ComponentEvent) -> Nil {
  process.send(state.core, protocol.FromComponent(event))
}
