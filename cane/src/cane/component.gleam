//// Component actor owning lifecycle phase, effect iterator, table, undo stack,
//// and committed view. Core coordinates it through async messages.

import cane/effect as eff
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/ffi
import cane/step_result as sr
import cane/types.{
  type ComponentId, type Key, type Value, CustomFailed, DuplicateProvide,
  UndeclaredProvide, UndoFailed, UnsupportedStep,
}
import cane/undo
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/string

pub type ComponentHandle =
  ffi.Subject(protocol.ComponentMessage)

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
    core: ffi.Subject(protocol.CoreMessage),
    subject: ffi.Subject(protocol.ComponentMessage),
    stopping: Bool,
    table: Dict(Key, Value),
    view: Dict(Key, ComponentId),
    undo: List(undo.Undo),
    phase: Phase,
  )
}

pub fn start(
  id: ComponentId,
  schema: eff.ComponentSchema,
  core: ffi.Subject(protocol.CoreMessage),
) -> Result(ComponentHandle, actor.StartError) {
  let init = fn(subject) {
    ActorState(
      id: id,
      schema: schema,
      core: core,
      subject: subject,
      stopping: False,
      table: dict.new(),
      view: dict.new(),
      undo: [],
      phase: Inactive,
    )
  }
  rt.start_with_subject(init, handle_message)
}

pub fn send(handle: ComponentHandle, message: protocol.ComponentMessage) {
  ffi.send(handle, message)
}

fn handle_message(state: ActorState, message: protocol.ComponentMessage) {
  case message {
    protocol.StartLoad(view) -> {
      let effect = state.schema.effect()
      let state = ActorState(..state, stopping: False, undo: [])
      let state =
        ActorState(..state, view: view, phase: Loading(effect, sr.Nothing))
      actor.continue(run_loading(state))
    }
    protocol.BeginStop -> actor.continue(request_stop(state))
    protocol.ContinueUnload -> actor.continue(unload_all(state))
    protocol.ResolveKey(key) -> {
      emit(state, protocol.ResolvedKey(provider_of(state, key)))
      actor.continue(state)
    }
    protocol.ReadBinding(key) -> {
      let value = case dict.get(state.table, key) {
        Ok(found) -> Some(found)
        Error(_) -> None
      }
      emit(state, protocol.BindingValue(value))
      actor.continue(state)
    }
    protocol.CustomFinished(result) ->
      actor.continue(custom_done(state, result))
    protocol.Stop -> actor.stop()
  }
}

fn run_loading(state: ActorState) {
  case state.phase {
    Loading(effect, input) ->
      case state.stopping {
        True -> unload(state, [], False)
        False ->
          case view_unchanged(state) {
            False -> unload(state, [], False)
            True ->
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

fn view_unchanged(state: ActorState) -> Bool {
  case
    ffi.call(state.core, protocol.call_timeout_ms, fn(reply) {
      protocol.CheckView(reply, state.id)
    })
  {
    Ok(target) -> target == state.view
    Error(_) -> False
  }
}

fn apply_step(state: ActorState, step: eff.Step, next: eff.Effect) {
  case step {
    eff.Provide(key, value) -> provide(state, key, value, next)
    eff.Custom(run) -> start_custom(state, run, next)
    eff.Operate(..) ->
      unload(state, [UnsupportedStep(state.id, "operate")], True)
    eff.Instantiate(..) ->
      unload(state, [UnsupportedStep(state.id, "instantiate")], True)
  }
}

fn provide(state: ActorState, key, value, next) {
  case list.contains(state.schema.provides, key) {
    False -> unload(state, [UndeclaredProvide(state.id, key)], True)
    True ->
      case dict.has_key(state.table, key) {
        True -> unload(state, [DuplicateProvide(state.id, key)], True)
        False -> {
          let item = undo.RemoveOwnBinding(state.id, key)
          let state =
            ActorState(..state, table: dict.insert(state.table, key, value))
          let state = ActorState(..state, undo: [item, ..state.undo])
          let state = ActorState(..state, phase: Loading(next, sr.Nothing))
          run_loading(state)
        }
      }
  }
}

fn start_custom(state: ActorState, run, next) {
  let state = ActorState(..state, phase: Loading(next, sr.Nothing))
  let subject = state.subject
  ffi.spawn_custom(run, fn(result) {
    ffi.send(subject, protocol.CustomFinished(result))
  })
  emit(state, protocol.LoadWaiting(state.id))
  state
}

fn custom_done(state: ActorState, result) {
  case state.phase {
    Loading(effect, _) -> {
      let #(outcome, registered) = case result {
        Ok(#(value, undos)) -> #(Ok(value), undos)
        Error(#(reason, undos)) -> #(Error(reason), undos)
      }
      let items = list.map(registered, undo.Custom)
      let stack = list.fold(items, state.undo, fn(acc, item) { [item, ..acc] })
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

fn unload(state: ActorState, errors, blocked) {
  let state = ActorState(..state, phase: Unloading)
  emit(state, protocol.EnteredUnloading(state.id, errors, blocked))
  state
}

fn activate(state: ActorState) {
  let keys = dict.keys(state.table) |> list.sort(string.compare)
  let state = ActorState(..state, phase: Active)
  emit(state, protocol.BecameActive(state.id, keys))
  state
}

fn request_stop(state: ActorState) {
  case state.phase {
    Active -> unload(state, [], False)
    _ -> ActorState(..state, stopping: True)
  }
}

fn unload_all(state: ActorState) {
  case state.phase {
    Unloading -> {
      let #(state, errors) = drain(state, state.undo, [])
      let state = ActorState(..state, phase: Inactive, undo: [])
      let state = ActorState(..state, view: dict.new())
      emit(state, protocol.BecameInactive(state.id, errors))
      state
    }
    _ -> state
  }
}

fn drain(state: ActorState, stack, errors) {
  case stack {
    [] -> #(state, errors)
    [item, ..rest] -> {
      let #(state, more) = apply_undo(state, item)
      drain(state, rest, list.append(errors, more))
    }
  }
}

fn apply_undo(state: ActorState, item: undo.Undo) {
  case item {
    undo.RemoveOwnBinding(component, key) ->
      case component == state.id {
        True -> #(ActorState(..state, table: dict.delete(state.table, key)), [])
        False -> #(state, [UndoFailed(state.id, "foreign binding")])
      }
    undo.RestoreProviderValue(provider, key, previous) ->
      case provider == state.id {
        True -> #(
          ActorState(..state, table: restore(state.table, key, previous)),
          [],
        )
        False -> #(state, [UndoFailed(state.id, "foreign provider")])
      }
    undo.RetireChild(_) -> #(state, [UndoFailed(state.id, "child")])
    undo.Custom(run) ->
      case ffi.guard(run) {
        Ok(_) -> #(state, [])
        Error(reason) -> #(state, [UndoFailed(state.id, reason)])
      }
  }
}

fn restore(table, key, previous) {
  case previous {
    Some(value) -> dict.insert(table, key, value)
    None -> dict.delete(table, key)
  }
}

fn provider_of(state: ActorState, key: Key) {
  case dict.get(state.view, key) {
    Ok(provider) -> Some(provider)
    Error(_) ->
      case state.phase, list.contains(state.schema.provides, key) {
        Active, True -> Some(state.id)
        _, _ -> None
      }
  }
}

fn emit(state: ActorState, event: protocol.ComponentEvent) {
  ffi.send(state.core, protocol.FromComponent(event))
}
