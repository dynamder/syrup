import cane/core
import cane/protocol
import cane/runtime/actor as rt
import cane/runtime/process
import cane/supervisor
import gleam/dynamic
import gleam/option.{None, Some}
import gleam/otp/actor
import support

type EchoMessage {
  Add(value: Int, reply: process.ActorRef(Int))
  Bump(value: Int)
  Current(reply: process.ActorRef(Int))
}

fn handle_echo(
  state: Int,
  message: EchoMessage,
) -> actor.Next(Int, EchoMessage) {
  case message {
    Add(value, reply) -> {
      let next = state + value
      process.send(reply, next)
      actor.continue(next)
    }
    Bump(value) -> actor.continue(state + value)
    Current(reply) -> {
      process.send(reply, state)
      actor.continue(state)
    }
  }
}

pub fn actor_start_call_and_send_test() -> Int {
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_subject: process.ActorRef(EchoMessage)) -> Int { 0 },
      handle_echo,
      None,
    )
  let handle = started.data
  let assert 5 =
    process.call(handle, 1000, fn(reply: process.ActorRef(Int)) -> EchoMessage {
      Add(value: 5, reply:)
    })
  process.send(handle, Bump(3))
  let assert 8 =
    process.call(handle, 1000, fn(reply: process.ActorRef(Int)) -> EchoMessage {
      Current(reply:)
    })
}

pub fn core_supervisor_baseline_test() -> Nil {
  let assert Ok(supervised) = supervisor.start()
  let schema =
    support.provides_schema("supervised", [], [#("k", dynamic.string("ok"))])
  let assert Ok(outcome) = core.insert(supervised.core, None, schema)
  assert outcome.errors == []
  let idle = support.schema_done("supervised-idle", [], [])
  let assert Ok(second) = core.insert(supervised.core, None, idle)
  assert second.errors == []
  assert second.value != outcome.value
  let assert Ok(settled) = core.settle(supervised.core)
  assert settled.errors == []
  assert settled.value == protocol.Stable
  let assert Ok(found) = core.lookup(supervised.core, outcome.value, "k")
  let assert Some(value) = found.value
  assert support.decode_string(value) == Ok("ok")
  supervisor.stop(supervised)
}
