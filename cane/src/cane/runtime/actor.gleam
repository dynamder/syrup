//// Real OTP actor boundary shared by the core and component processes.

import cane/runtime/ffi
import gleam/otp/actor
import gleam/result

@external(erlang, "cane_runtime_ffi", "actor_select_monitored")
fn select_monitored(
  value: a,
  subject: ffi.Subject(message),
  on_down: fn(ffi.Pid, ffi.MonitorRef, String) -> message,
) -> a

pub fn start_with_subject(init: fn(ffi.Subject(message)) -> state, handler) {
  let initialise = fn(default_subject) {
    let subject = ffi.coerce_subject(default_subject)
    Ok(actor.initialised(init(subject)) |> actor.returning(subject))
  }
  actor.new_with_initialiser(5000, initialise)
  |> actor.on_message(handler)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

pub fn start_with_down(init, handler, on_down) {
  let initialise = fn(default_subject) {
    let subject = ffi.coerce_subject(default_subject)
    let initialised =
      actor.initialised(init(subject))
      |> actor.returning(subject)
      |> select_monitored(subject, on_down)
    Ok(initialised)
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
