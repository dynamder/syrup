import gleam/dynamic.{type Dynamic}

pub type Subject(message)

pub type Pid

pub type MonitorRef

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
  deliver: fn(
    Result(#(Dynamic, List(fn() -> Nil)), #(String, List(fn() -> Nil))),
  ) -> Nil,
) -> Nil

@external(erlang, "cane_runtime_ffi", "register_undo")
pub fn register_undo(run: fn() -> Nil) -> Nil

@external(erlang, "cane_runtime_ffi", "subject_pid")
pub fn subject_pid(subject: Subject(message)) -> Pid

@external(erlang, "cane_runtime_ffi", "monitor_process")
pub fn monitor(pid: Pid) -> MonitorRef

@external(erlang, "cane_runtime_ffi", "link_process")
pub fn link(pid: Pid) -> Nil

@external(erlang, "cane_runtime_ffi", "demonitor_process")
pub fn demonitor(ref: MonitorRef) -> Nil

@external(erlang, "cane_runtime_ffi", "safe_call")
pub fn safe_call(
  subject: Subject(message),
  timeout: Int,
  make: fn(Subject(reply)) -> message,
) -> Result(reply, String)

@external(erlang, "cane_runtime_ffi", "kill_process")
pub fn kill_process(pid: Pid) -> Nil

@external(erlang, "cane_runtime_ffi", "identity")
pub fn to_dynamic(value: a) -> Dynamic

@external(erlang, "cane_runtime_ffi", "println")
pub fn println(text: String) -> Nil

@external(erlang, "cane_runtime_ffi", "actor_select_monitored")
pub fn select_monitored(
  value: a,
  subject: Subject(message),
  on_down: fn(Pid, MonitorRef, String) -> message,
) -> a
