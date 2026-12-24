import cane/types
import gleam/dynamic.{type Dynamic}

pub type Subject(message)

pub type Pid

@external(erlang, "cane_runtime_ffi", "identity")
pub fn coerce_subject(a: anything) -> Subject(message)

@external(erlang, "cane_runtime_ffi", "identity")
pub fn coerce_pid(a: anything) -> Pid

@external(erlang, "cane_runtime_ffi", "new_subject")
pub fn new_subject() -> Subject(message)

@external(erlang, "cane_runtime_ffi", "send")
pub fn send(subject: Subject(message), message: message) -> Nil

@external(erlang, "cane_runtime_ffi", "call")
pub fn call(
  subject: Subject(message),
  timeout: Int,
  make: fn(Subject(reply)) -> message,
) -> reply

@external(erlang, "cane_runtime_ffi", "receive_message")
pub fn receive(subject: Subject(message), timeout: Int) -> Result(message, Nil)

@external(erlang, "cane_runtime_ffi", "guard")
pub fn guard(run: fn() -> a) -> Result(a, String)

@external(erlang, "cane_runtime_ffi", "stop_supervisor")
pub fn stop_supervisor(pid: Pid, timeout: Int) -> Nil

@external(erlang, "cane_runtime_ffi", "spawn_custom")
pub fn spawn_custom(
  run: fn() -> Dynamic,
  deliver: fn(types.CustomResult) -> Nil,
) -> Nil

@external(erlang, "cane_runtime_ffi", "register_undo")
pub fn register_undo(run: fn() -> Nil) -> Nil
