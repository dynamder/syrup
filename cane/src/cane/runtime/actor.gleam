//// Real OTP actor boundary shared by the core and component processes.

import cane/runtime/process
import gleam/option
import gleam/otp/actor
import gleam/result

/// Links the started actor to `parent` when supplied. Abnormal exits of either
/// side propagate along the link; graceful `normal` exits do not.
pub fn start_and_link_to(
  init: fn(process.ActorRef(message)) -> state,
  handler: fn(state, message) -> actor.Next(state, message),
  to_process: option.Option(process.Pid),
) -> actor.StartResult(process.ActorRef(message)) {
  let initialise = fn(default_subject: anything) -> Result(
    actor.Initialised(state, message, process.ActorRef(message)),
    String,
  ) {
    let subject = process.coerce_ref(default_subject)
    case to_process {
      option.Some(pid) -> process.link(pid)
      option.None -> Nil
    }
    Ok(actor.initialised(init(subject)) |> actor.returning(subject))
  }
  actor.new_with_initialiser(5000, initialise)
  |> actor.on_message(handler)
  |> actor.start
}

pub fn start_with_down_handler(
  init: fn(process.ActorRef(message)) -> Result(state, String),
  handler: fn(state, message) -> actor.Next(state, message),
  on_down: fn(process.Pid, process.MonitorRef, String) -> message,
) -> Result(process.ActorRef(message), actor.StartError) {
  let initialise = fn(default_subject: anything) -> Result(
    actor.Initialised(state, message, process.ActorRef(message)),
    String,
  ) {
    let subject = process.coerce_ref(default_subject)
    case init(subject) {
      Error(reason) -> Error(reason)
      Ok(state) ->
        Ok(
          actor.initialised(state)
          |> actor.returning(subject)
          |> process.select_monitored(subject, on_down),
        )
    }
  }
  actor.new_with_initialiser(5000, initialise)
  |> actor.on_message(handler)
  |> actor.start
  |> result.map(
    fn(started: actor.Started(process.ActorRef(message))) -> process.ActorRef(
      message,
    ) {
      started.data
    },
  )
}

pub fn start_child(
  timeout: Int,
  init: fn(process.ActorRef(message)) -> Result(state, String),
  handler: fn(state, message) -> actor.Next(state, message),
  on_down: fn(process.Pid, process.MonitorRef, String) -> message,
) -> actor.StartResult(Nil) {
  let initialise = fn(default_subject: anything) -> Result(
    actor.Initialised(state, message, Nil),
    String,
  ) {
    let subject = process.coerce_ref(default_subject)
    case init(subject) {
      Ok(state) ->
        Ok(process.select_monitored(actor.initialised(state), subject, on_down))
      Error(reason) -> Error(reason)
    }
  }
  actor.new_with_initialiser(timeout, initialise)
  |> actor.on_message(handler)
  |> actor.start
}
