//// Component actor owning lifecycle phase, effect iterator, local symbol
//// table, undo stack, and dependency providers. Core coordinates it through
//// async messages.

import cane/component/id.{type ComponentId}
import cane/component/peer
import cane/component/symbol_table.{
  type OperationArg, type OperationOutcome, type SymbolTable, type Value,
}
import cane/effect as eff
import cane/key.{type Key}
import cane/protocol.{
  type CoreError, type EnvError, CallFailed, CallProviderMissing,
  CoreComponentStartFailed, CoreEnvError, CoreUnavailable, CustomFailed,
  DuplicateProvide, InstantiateFailed, UndeclaredProvide, UndoFailed,
  UndoProviderMissing,
}
import cane/provider_index.{type DependencyProviders, restricted_to}
import cane/runtime/actor as rt
import cane/runtime/process
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string

pub type ComponentHandle =
  process.ActorRef(protocol.ComponentMessage)

type Phase {
  Inactive
  Loading(eff.Effect, eff.EffectFeedback)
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
    bindings: SymbolTable,
    committed_dependency_providers: DependencyProviders(ComponentId),
    dependency_refs: DependencyProviders(
      process.ActorRef(protocol.ComponentMessage),
    ),
    undo: List(eff.Undo),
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
      bindings: symbol_table.empty(),
      committed_dependency_providers: dict.new(),
      dependency_refs: dict.new(),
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
    protocol.CoreRequestedComponentLoad(dependency_providers, dependency_refs) -> {
      let effect = state.schema.effect()
      let state = ActorState(..state, stopping: False, undo: [])
      let state =
        ActorState(
          ..state,
          committed_dependency_providers: dependency_providers,
          dependency_refs: dependency_refs,
          phase: Loading(effect, eff.Nothing),
        )
      actor.continue(run_loading(state))
    }
    protocol.CoreRequestedDependencyProvidersUpdate(
      dependency_providers,
      dependency_refs,
    ) ->
      actor.continue(apply_dependency_update(
        state,
        dependency_providers,
        dependency_refs,
      ))
    protocol.CoreRequestedComponentStop -> actor.continue(request_stop(state))
    protocol.CoreGrantedUnloadContinuation -> actor.continue(unload_all(state))
    protocol.CoreRequestedKeyResolution(key) -> {
      emit(
        state,
        protocol.ComponentResolvedDependencyKey(provider_for_key(state, key)),
      )
      actor.continue(state)
    }
    protocol.CoreRequestedBindingRead(key) -> {
      let value = case symbol_table.value(state.bindings, key) {
        Ok(found) -> Some(found)
        Error(_) -> None
      }
      emit(state, protocol.ComponentReturnedBindingValue(value))
      actor.continue(state)
    }
    protocol.ComponentRequestedBindingCall(reply, key, op, arg) -> {
      let #(state, result) = provider_call(state, key, op, arg)
      process.send(reply, result)
      actor.continue(state)
    }
    protocol.ComponentRequestedBindingRestore(reply, key, previous) ->
      restore_binding(state, reply, key, previous)
    protocol.CustomTaskReportedCompletion(result) ->
      actor.continue(custom_done(state, result))
    protocol.CoreRequestedComponentTermination -> actor.stop()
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
              case eff.advance(effect, input) {
                #(eff.Provide(key, value), next) ->
                  provide(state, key, value, next)
                #(eff.Call(key, op, arg), next) ->
                  handle_call(state, key, op, arg, next)
                #(eff.Instantiate(schema), next) ->
                  instantiate(state, schema, next)
                #(eff.RunCustom(run), next) -> start_custom(state, run, next)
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
      protocol.request_timeout_ms,
      fn(reply: process.ActorRef(Result(DependencyProviders(ComponentId), Nil))) -> protocol.CoreMessage {
        protocol.ComponentRequestedCurrentDependencyProviders(reply, state.id)
      },
    )
  {
    Ok(Ok(current_providers)) ->
      Ok(
        restricted_to(current_providers, eff.required_keys(state.schema.deps))
        == restricted_to(
          state.committed_dependency_providers,
          eff.required_keys(state.schema.deps),
        ),
      )
    Ok(Error(_)) -> Error("dependency providers unavailable")
    Error(reason) -> Error(reason)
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
      protocol.request_timeout_ms,
      fn(reply: process.ActorRef(Result(ComponentId, CoreError))) -> protocol.CoreMessage {
        protocol.ComponentRequestedChildInstantiation(reply, state.id, schema)
      },
    )
  {
    Ok(Ok(child)) -> {
      let item = eff.RetireChild(child)
      let state = ActorState(..state, undo: [item, ..state.undo])
      run_loading(
        ActorState(..state, phase: Loading(next, eff.Component(child))),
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
    True -> {
      let operations = case dict.get(state.schema.operations, key) {
        Ok(key_operations) -> key_operations
        Error(_) -> dict.new()
      }
      case symbol_table.bind(state.bindings, key, value, operations) {
        Error(_) -> unload(state, [DuplicateProvide(state.id, key)], True)
        Ok(bindings) -> {
          let item = eff.RemoveOwnBinding(state.id, key)
          let state = ActorState(..state, bindings: bindings)
          let state = ActorState(..state, undo: [item, ..state.undo])
          let state = ActorState(..state, phase: Loading(next, eff.Nothing))
          run_loading(state)
        }
      }
    }
  }
}

fn handle_call(
  state: ActorState,
  key: Key,
  op: String,
  arg: OperationArg,
  next: eff.Effect,
) -> ActorState {
  case dict.get(state.committed_dependency_providers, key) {
    Ok(provider) ->
      case provider != state.id {
        True -> foreign_call(state, provider, key, op, arg, next)
        False -> call_own_or_missing(state, key, op, arg, next)
      }
    Error(_) -> call_own_or_missing(state, key, op, arg, next)
  }
}

fn call_own_or_missing(
  state: ActorState,
  key: Key,
  op: String,
  arg: OperationArg,
  next: eff.Effect,
) -> ActorState {
  case list.contains(state.schema.provides, key) {
    True -> own_call(state, key, op, arg, next)
    False -> missing_call(state, key, next)
  }
}

fn missing_call(state: ActorState, key: Key, next: eff.Effect) -> ActorState {
  case is_optional_key(state, key) {
    True ->
      continue_unavailable(state, next, "optional dependency missing: " <> key)
    False -> unload(state, [CallProviderMissing(state.id, key)], True)
  }
}

fn failed_call(
  state: ActorState,
  key: Key,
  reason: String,
  next: eff.Effect,
) -> ActorState {
  case is_optional_key(state, key) {
    True -> continue_unavailable(state, next, reason)
    False -> unload(state, [CallFailed(state.id, key, reason)], True)
  }
}

fn is_optional_key(state: ActorState, key: Key) -> Bool {
  list.contains(eff.optional_keys(state.schema.deps), key)
}

fn continue_unavailable(
  state: ActorState,
  next: eff.Effect,
  reason: String,
) -> ActorState {
  run_loading(
    ActorState(..state, phase: Loading(next, eff.Unavailable(reason))),
  )
}

fn own_call(
  state: ActorState,
  key: Key,
  op: String,
  arg: OperationArg,
  next: eff.Effect,
) -> ActorState {
  case symbol_table.call(state.bindings, key, op, arg) {
    Error(reason) -> unload(state, [CallFailed(state.id, key, reason)], True)
    Ok(#(bindings, previous, outcome)) -> {
      let item = eff.RestoreProviderValue(state.id, key, previous)
      let state =
        ActorState(..state, bindings: bindings, undo: [item, ..state.undo])
      run_loading(ActorState(..state, phase: Loading(next, eff.Value(outcome))))
    }
  }
}

fn foreign_call(
  state: ActorState,
  provider: ComponentId,
  key: Key,
  op: String,
  arg: OperationArg,
  next: eff.Effect,
) -> ActorState {
  case provider_handle(state.core, provider) {
    Error(reason) -> failed_call(state, key, reason, next)
    Ok(Error(_)) -> missing_call(state, key, next)
    Ok(Ok(handle)) -> {
      case
        process.safe_call(
          handle,
          protocol.call_timeout_ms,
          fn(reply: process.ActorRef(protocol.CallResult)) -> protocol.ComponentMessage {
            protocol.ComponentRequestedBindingCall(reply, key, op, arg)
          },
        )
      {
        Ok(Ok(#(previous, outcome))) -> {
          let item = eff.RestoreProviderValue(provider, key, previous)
          let state = ActorState(..state, undo: [item, ..state.undo])
          run_loading(
            ActorState(..state, phase: Loading(next, eff.Value(outcome))),
          )
        }
        Ok(Error(reason)) -> failed_call(state, key, reason, next)
        Error(reason) -> {
          case reason == protocol.timeout_reason {
            True ->
              process.send(
                state.core,
                protocol.ComponentReportedProviderUnresponsive(provider),
              )
            False -> Nil
          }
          failed_call(state, key, reason, next)
        }
      }
    }
  }
}

fn provider_call(
  state: ActorState,
  key: Key,
  op: String,
  arg: OperationArg,
) -> #(ActorState, protocol.CallResult) {
  case state.phase {
    Active ->
      case symbol_table.call(state.bindings, key, op, arg) {
        Error(reason) -> #(state, Error(reason))
        Ok(#(bindings, previous, outcome)) -> #(
          ActorState(..state, bindings: bindings),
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
    Active -> restore_binding_reply(state, reply, key, previous)
    Unloading -> restore_binding_reply(state, reply, key, previous)
    _ -> {
      process.send(reply, Error("provider not available"))
      actor.continue(state)
    }
  }
}

fn restore_binding_reply(
  state: ActorState,
  reply: process.ActorRef(Result(Nil, String)),
  key: Key,
  previous: Option(Value),
) -> actor.Next(ActorState, protocol.ComponentMessage) {
  case restore_previous_value(state.bindings, key, previous) {
    Ok(bindings) -> {
      process.send(reply, Ok(Nil))
      actor.continue(ActorState(..state, bindings: bindings))
    }
    Error(reason) -> {
      process.send(reply, Error(reason))
      actor.continue(state)
    }
  }
}

fn restore_previous_value(
  bindings: symbol_table.SymbolTable,
  key: Key,
  previous: Option(Value),
) -> Result(symbol_table.SymbolTable, String) {
  case previous {
    Some(value) -> symbol_table.rebind_value(bindings, key, value)
    None -> Ok(symbol_table.unbind(bindings, key))
  }
}

fn provider_handle(
  core: process.ActorRef(protocol.CoreMessage),
  provider: ComponentId,
) -> Result(Result(process.ActorRef(protocol.ComponentMessage), Nil), String) {
  process.safe_call(
    core,
    protocol.request_timeout_ms,
    fn(
      reply: process.ActorRef(
        Result(process.ActorRef(protocol.ComponentMessage), Nil),
      ),
    ) -> protocol.CoreMessage {
      protocol.ComponentRequestedProviderHandle(reply, provider)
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
          protocol.call_timeout_ms,
          fn(reply: process.ActorRef(Result(Nil, String))) -> protocol.ComponentMessage {
            protocol.ComponentRequestedBindingRestore(reply, key, previous)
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
  let state = ActorState(..state, phase: Loading(next, eff.Nothing))
  let subject = state.subject
  process.spawn_custom(run, fn(result: process.CustomResult) -> Nil {
    process.send(subject, protocol.CustomTaskReportedCompletion(result))
  })
  emit(state, protocol.ComponentWaitedForCustomResult(state.id))
  state
}

fn custom_done(state: ActorState, result: process.CustomResult) -> ActorState {
  case state.phase {
    Loading(effect, _) -> {
      let #(outcome, registered) = case result {
        Ok(#(value, undos)) -> #(Ok(value), undos)
        Error(#(reason, undos)) -> #(Error(reason), undos)
      }
      let items = list.map(registered, eff.CustomUndo)
      let stack =
        list.fold(
          items,
          state.undo,
          fn(acc: List(eff.Undo), item: eff.Undo) -> List(eff.Undo) {
            [item, ..acc]
          },
        )
      let state = ActorState(..state, undo: stack)
      case outcome {
        Ok(value) ->
          run_loading(
            ActorState(..state, phase: Loading(effect, eff.Custom(value))),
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
  emit(
    state,
    protocol.ComponentEnteredUnloadingState(state.id, errors, blocked),
  )
  state
}

fn activate(state: ActorState) -> ActorState {
  let keys = symbol_table.keys(state.bindings) |> list.sort(string.compare)
  let state = ActorState(..state, phase: Active)
  emit(state, protocol.ComponentEnteredActiveState(state.id, keys))
  deliver_initial_dependencies(state)
}

fn deliver_initial_dependencies(state: ActorState) -> ActorState {
  state.dependency_refs
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.fold(state, fn(state: ActorState, pair) {
    let #(key, handle) = pair
    deliver_event(state, peer.DependencyAdded(key, provider_peer(handle)))
  })
}

type DependencyChange {
  ProviderRemoved(Key)
  ProviderAdded(Key)
}

fn apply_dependency_update(
  state: ActorState,
  dependency_providers: DependencyProviders(ComponentId),
  dependency_refs: DependencyProviders(
    process.ActorRef(protocol.ComponentMessage),
  ),
) -> ActorState {
  let changes =
    dependency_changes(
      state.committed_dependency_providers,
      dependency_providers,
    )
  let state =
    ActorState(
      ..state,
      committed_dependency_providers: dependency_providers,
      dependency_refs: dependency_refs,
    )
  list.fold(
    changes,
    state,
    fn(state: ActorState, change: DependencyChange) -> ActorState {
      case change {
        ProviderRemoved(key) ->
          deliver_event(state, peer.DependencyRemoved(key))
        ProviderAdded(key) ->
          case dict.get(state.dependency_refs, key) {
            Ok(handle) ->
              deliver_event(
                state,
                peer.DependencyAdded(key, provider_peer(handle)),
              )
            Error(_) -> state
          }
      }
    },
  )
}

fn dependency_changes(
  previous: DependencyProviders(ComponentId),
  next: DependencyProviders(ComponentId),
) -> List(DependencyChange) {
  list.append(dict.keys(previous), dict.keys(next))
  |> list.unique
  |> list.sort(string.compare)
  |> list.flat_map(fn(key: Key) -> List(DependencyChange) {
    case dict.get(previous, key), dict.get(next, key) {
      Ok(old_provider), Ok(new_provider) if old_provider == new_provider -> []
      Ok(_), Ok(_) -> [ProviderRemoved(key), ProviderAdded(key)]
      Ok(_), Error(_) -> [ProviderRemoved(key)]
      Error(_), Ok(_) -> [ProviderAdded(key)]
      Error(_), Error(_) -> []
    }
  })
}

fn deliver_event(state: ActorState, event: peer.Event) -> ActorState {
  case state.phase, state.schema.on_event {
    Active, Some(handler) ->
      case process.guard(fn() { handler(event) }) {
        Ok(_) -> state
        Error(reason) -> unload(state, [CustomFailed(state.id, reason)], True)
      }
    _, _ -> state
  }
}

fn provider_peer(
  handle: process.ActorRef(protocol.ComponentMessage),
) -> peer.Peer {
  peer.new(fn(key: Key, op: String, arg: OperationArg) -> Result(
    OperationOutcome,
    String,
  ) {
    case
      process.safe_call(
        handle,
        protocol.call_timeout_ms,
        fn(reply: process.ActorRef(protocol.CallResult)) -> protocol.ComponentMessage {
          protocol.ComponentRequestedBindingCall(reply, key, op, arg)
        },
      )
    {
      Ok(Ok(#(_previous, outcome))) -> Ok(outcome)
      Ok(Error(reason)) -> Error(reason)
      Error(reason) -> Error(reason)
    }
  })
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
      let state =
        ActorState(
          ..state,
          committed_dependency_providers: dict.new(),
          dependency_refs: dict.new(),
        )
      emit(state, protocol.ComponentEnteredInactiveState(state.id, errors))
      state
    }
    _ -> state
  }
}

fn drain(
  state: ActorState,
  stack: List(eff.Undo),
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
  item: eff.Undo,
) -> #(ActorState, List(EnvError)) {
  case item {
    eff.RemoveOwnBinding(component, key) ->
      case component == state.id {
        True -> #(
          ActorState(
            ..state,
            bindings: symbol_table.unbind(state.bindings, key),
          ),
          [],
        )
        False -> #(state, [UndoFailed(state.id, "foreign binding")])
      }
    eff.RestoreProviderValue(provider, key, previous) ->
      case provider == state.id {
        True ->
          case restore_previous_value(state.bindings, key, previous) {
            Ok(bindings) -> #(ActorState(..state, bindings: bindings), [])
            Error(reason) -> #(state, [UndoFailed(state.id, reason)])
          }
        False -> restore_binding_on_provider(state, provider, key, previous)
      }
    eff.RetireChild(root) -> {
      case
        process.safe_call(
          state.core,
          protocol.request_timeout_ms,
          fn(reply: process.ActorRef(Nil)) -> protocol.CoreMessage {
            protocol.ComponentRequestedSubtreeRetirement(reply, root)
          },
        )
      {
        Ok(_) -> #(state, [])
        Error(reason) -> #(state, [CoreUnavailable(state.id, reason)])
      }
    }
    eff.CustomUndo(run) ->
      case process.guard(run) {
        Ok(_) -> #(state, [])
        Error(reason) -> #(state, [UndoFailed(state.id, reason)])
      }
  }
}

fn provider_for_key(state: ActorState, key: Key) -> Option(ComponentId) {
  case dict.get(state.committed_dependency_providers, key) {
    Ok(provider) -> Some(provider)
    Error(_) ->
      case state.phase, list.contains(state.schema.provides, key) {
        Active, True -> Some(state.id)
        _, _ -> None
      }
  }
}

fn emit(state: ActorState, event: protocol.ComponentEvent) -> Nil {
  process.send(state.core, protocol.ComponentReportedEvent(event))
}
