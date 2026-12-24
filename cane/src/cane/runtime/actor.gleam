//// Real OTP actor boundary shared by the core and component processes.

import cane/runtime/ffi
import gleam/otp/actor
import gleam/result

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

pub fn start_child(timeout: Int, init, handler) {
  let initialise = fn(default_subject) {
    case init(ffi.coerce_subject(default_subject)) {
      Ok(state) -> Ok(actor.initialised(state))
      Error(reason) -> Error(reason)
    }
  }
  actor.new_with_initialiser(timeout, initialise)
  |> actor.on_message(handler)
  |> actor.start
}
