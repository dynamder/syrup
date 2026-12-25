//// Opaque process and actor-facing API used by non-runtime modules and tests.
////
//// This is the only process API domain modules should import; the external
//// declarations stay confined to `runtime/ffi`.

import cane/runtime/ffi
import gleam/dynamic.{type Dynamic}

/// Opaque mailbox reference produced by `new_ref` or returned by an actor.
pub opaque type ActorRef(message) {
  ActorRef(ffi.Subject(message))
}

/// Opaque process reference used by monitors, links, and termination.
pub opaque type Pid {
  Pid(ffi.Pid)
}

/// Opaque monitor reference returned by `monitor`.
pub opaque type MonitorRef {
  MonitorRef(ffi.MonitorRef)
}

pub type CustomResult =
  Result(#(Dynamic, List(fn() -> Nil)), #(String, List(fn() -> Nil)))

pub fn new_ref() -> ActorRef(message) {
  ActorRef(ffi.new_subject())
}

pub fn coerce_ref(value: anything) -> ActorRef(message) {
  ActorRef(ffi.coerce_subject(value))
}

pub fn coerce_pid(value: anything) -> Pid {
  Pid(ffi.coerce_pid(value))
}

pub fn send(ref: ActorRef(message), message: message) -> Nil {
  let ActorRef(subject) = ref
  ffi.send(subject, message)
}

pub fn call(
  ref: ActorRef(message),
  timeout: Int,
  make: fn(ActorRef(reply)) -> message,
) -> reply {
  let ActorRef(subject) = ref
  ffi.call(subject, timeout, fn(reply: ffi.Subject(reply)) -> message {
    make(ActorRef(reply))
  })
}

pub fn safe_call(
  ref: ActorRef(message),
  timeout: Int,
  make: fn(ActorRef(reply)) -> message,
) -> Result(reply, String) {
  let ActorRef(subject) = ref
  ffi.safe_call(subject, timeout, fn(reply: ffi.Subject(reply)) -> message {
    make(ActorRef(reply))
  })
}

pub fn receive(ref: ActorRef(message), timeout: Int) -> Result(message, Nil) {
  let ActorRef(subject) = ref
  ffi.receive(subject, timeout)
}

pub fn monitor(pid: Pid) -> MonitorRef {
  let Pid(raw) = pid
  MonitorRef(ffi.monitor(raw))
}

pub fn demonitor(ref: MonitorRef) -> Nil {
  let MonitorRef(raw) = ref
  ffi.demonitor(raw)
}

pub fn link(pid: Pid) -> Nil {
  let Pid(raw) = pid
  ffi.link(raw)
}

pub fn kill(pid: Pid) -> Nil {
  let Pid(raw) = pid
  ffi.kill_process(raw)
}

pub fn stop_supervisor(pid: Pid, timeout: Int) -> Nil {
  let Pid(raw) = pid
  ffi.stop_supervisor(raw, timeout)
}

pub fn subject_pid(ref: ActorRef(message)) -> Pid {
  let ActorRef(subject) = ref
  Pid(ffi.subject_pid(subject))
}

pub fn spawn_custom(
  run: fn() -> Dynamic,
  deliver: fn(CustomResult) -> Nil,
) -> Nil {
  ffi.spawn_custom(run, deliver)
}

pub fn register_undo(run: fn() -> Nil) -> Nil {
  ffi.register_undo(run)
}

pub fn to_dynamic(value: a) -> Dynamic {
  ffi.to_dynamic(value)
}

pub fn println(text: String) -> Nil {
  ffi.println(text)
}

pub fn guard(run: fn() -> a) -> Result(a, String) {
  ffi.guard(run)
}

pub fn select_monitored(
  initialised: a,
  ref: ActorRef(message),
  on_down: fn(Pid, MonitorRef, String) -> message,
) -> a {
  let ActorRef(subject) = ref
  ffi.select_monitored(
    initialised,
    subject,
    fn(pid: ffi.Pid, monitor: ffi.MonitorRef, reason: String) -> message {
      on_down(Pid(pid), MonitorRef(monitor), reason)
    },
  )
}
