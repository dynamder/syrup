//// Static supervisor that hosts the core actor for the fixed runtime shape.

import cane/core
import cane/protocol
import cane/runtime/process
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision

pub type Supervised {
  Supervised(core: core.CoreHandle, pid: process.Pid)
}

pub type SupervisorError {
  SupervisorStartFailed(actor.StartError)
  CoreHandleTimeout
}

pub fn start() -> Result(Supervised, SupervisorError) {
  let ready = process.new_ref()
  let child =
    supervision.worker(fn() -> actor.StartResult(Nil) {
      core.start_supervised_child(ready)
    })
  let builder =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(child)
  case static_supervisor.start(builder) {
    Error(e) -> Error(SupervisorStartFailed(e))
    Ok(started) ->
      case process.receive(ready, 5000) {
        Ok(core_handle) ->
          Ok(Supervised(core: core_handle, pid: process.coerce_pid(started.pid)))
        Error(_) -> Error(CoreHandleTimeout)
      }
  }
}

pub fn stop(s: Supervised) -> Nil {
  process.stop_supervisor(s.pid, protocol.request_timeout_ms)
}
