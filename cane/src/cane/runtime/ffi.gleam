import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}

pub type Process

pub type Monitor

pub type TaskOutcome(a) {
  TaskReturned(a)
  TaskCrashed(Dynamic)
  TaskTimedOut
}

pub type ReplyOutcome(a) {
  Replied(a)
  TimedOut
}

pub type Call(message) {
  Call(from: Process, tag: Dynamic, message: message)
}

@external(erlang, "cane_runtime_ffi", "spawn_monitor")
pub fn spawn_monitor(fun: fn(Process) -> a) -> #(Process, Monitor, Dynamic)

@external(erlang, "cane_runtime_ffi", "spawn_linked_monitor")
pub fn spawn_linked_monitor(
  fun: fn(Process) -> a,
) -> #(Process, Monitor, Dynamic)

@external(erlang, "cane_runtime_ffi", "await")
pub fn await(
  process: Process,
  monitor: Monitor,
  tag: Dynamic,
  timeout_ms: Int,
) -> TaskOutcome(a)

@external(erlang, "cane_runtime_ffi", "demonitor")
pub fn demonitor(monitor: Monitor) -> Nil

@external(erlang, "cane_runtime_ffi", "kill")
pub fn kill(process: Process) -> Nil

@external(erlang, "cane_runtime_ffi", "trap_exits")
pub fn trap_exits() -> Nil

@external(erlang, "cane_runtime_ffi", "send")
pub fn send(process: Process, message: a) -> Nil

@external(erlang, "cane_runtime_ffi", "send_tagged")
pub fn send_tagged(process: Process, tag: Dynamic, value: a) -> Nil

@external(erlang, "cane_runtime_ffi", "receive_message")
pub fn receive_message(timeout_ms: Int) -> Option(a)

@external(erlang, "cane_runtime_ffi", "request")
pub fn request(process: Process, message: a, timeout_ms: Int) -> ReplyOutcome(b)

@external(erlang, "cane_runtime_ffi", "send_call")
pub fn send_call(process: Process, message: a) -> Nil
