//// Real OTP actor boundary shared by the core and component processes.

import cane/runtime/ffi
import gleam/option
import gleam/otp/actor
import gleam/result

@external(erlang, "cane_runtime_ffi", "actor_select_monitored")
fn select_monitored(
  value: a,
  subject: ffi.Subject(message),
  on_down: fn(ffi.Pid, ffi.MonitorRef, String) -> message,
) -> a

pub fn start_with_subject(init: fn(ffi.Subject(message)) -> state, handler) {
  start_with_subject_linked(init, handler, option.None)
  |> result.map(fn(started) { started.data })
}

/// Links the started actor to `parent` when supplied. Abnormal exits of either
/// side propagate along the link; graceful `normal` exits do not.
pub fn start_with_subject_linked(
  init: fn(ffi.Subject(message)) -> state,
  handler,
  parent: option.Option(ffi.Pid),
) -> actor.StartResult(ffi.Subject(message)) {
  let initialise = fn(default_subject) {
    let subject = ffi.coerce_subject(default_subject)
    case parent {
      option.Some(pid) -> ffi.link(pid)
      option.None -> Nil
    }
    Ok(actor.initialised(init(subject)) |> actor.returning(subject))
  }
  actor.new_with_initialiser(5000, initialise)
  |> actor.on_message(handler)
  |> actor.start
}

pub fn start_with_down(
  init: fn(ffi.Subject(message)) -> Result(state, String),
  handler,
  on_down,
) {
  let initialise = fn(default_subject) {
    let subject = ffi.coerce_subject(default_subject)
    case init(subject) {
      Error(reason) -> Error(reason)
      Ok(state) ->
        Ok(
          actor.initialised(state)
          |> actor.returning(subject)
          |> select_monitored(subject, on_down),
        )
    }
  }
  actor.new_with_initialiser(5000, initialise)
  |> actor.on_message(handler)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

pub fn start_child(timeout: Int, init, handler, on_down) {
  let initialise = fn(default_subject) {
    let subject = ffi.coerce_subject(default_subject)
    case init(subject) {
      Ok(state) ->
        Ok(select_monitored(actor.initialised(state), subject, on_down))
      Error(reason) -> Error(reason)
    }
  }
  actor.new_with_initialiser(timeout, initialise)
  |> actor.on_message(handler)
  |> actor.start
}
