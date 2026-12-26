//// Runtime helpers for supervised startup, component wiring, typed lookups,
//// channels, and bounded expectations.

import cane
import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{type Value}
import cane/core
import cane/effect.{type ComponentSchema}
import cane/runtime/process as cane_process
import cane/supervisor
import cane_example/trace
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Runtime {
  Runtime(supervised: supervisor.Supervised, core: core.CoreHandle)
}

pub fn start() -> Runtime {
  let assert Ok(supervised) = cane.start_supervised()
  let supervisor.Supervised(core: core, ..) = supervised
  Runtime(supervised: supervised, core: core)
}

pub fn stop(runtime: Runtime) -> Nil {
  supervisor.stop(runtime.supervised)
}

pub fn insert(runtime: Runtime, schema: ComponentSchema) -> ComponentId {
  let assert Ok(outcome) = core.insert(runtime.core, None, schema)
  assert outcome.errors == []
  outcome.value
}

pub fn insert_expecting_failure(
  runtime: Runtime,
  schema: ComponentSchema,
) -> ComponentId {
  let assert Ok(outcome) = core.insert(runtime.core, None, schema)
  assert outcome.errors != []
  outcome.value
}

pub fn replace(
  runtime: Runtime,
  old: ComponentId,
  schema: ComponentSchema,
) -> ComponentId {
  let assert Ok(outcome) = core.replace(runtime.core, old, schema)
  assert outcome.errors == []
  outcome.value
}

pub fn retire(runtime: Runtime, component: ComponentId) -> Nil {
  let assert Ok(outcome) = core.retire(runtime.core, component)
  assert outcome.errors == []
  Nil
}

pub fn lookup(
  runtime: Runtime,
  caller: ComponentId,
  key_name: String,
  decoder: fn(Value) -> Result(a, String),
) -> Result(Option(a), String) {
  case core.lookup(runtime.core, caller, key_name) {
    Ok(outcome) ->
      case outcome.value {
        None -> Ok(None)
        Some(value) ->
          case decoder(value) {
            Ok(decoded) -> Ok(Some(decoded))
            Error(reason) -> Error(reason)
          }
      }
    Error(_) -> Error("lookup request failed")
  }
}

pub fn expect_lookup(
  runtime: Runtime,
  caller: ComponentId,
  key_name: String,
  decoder: fn(Value) -> Result(a, String),
) -> a {
  let assert Ok(Some(value)) = lookup(runtime, caller, key_name, decoder)
  value
}

pub fn expect_absent(
  runtime: Runtime,
  caller: ComponentId,
  key_name: String,
) -> Bool {
  case core.lookup(runtime.core, caller, key_name) {
    Ok(outcome) ->
      case outcome.value {
        None -> True
        Some(_) -> False
      }
    Error(_) -> False
  }
}

fn new_channel() -> #(process.Subject(a), cane_process.ActorRef(a)) {
  let subject = process.new_subject()
  #(subject, cane_process.coerce_ref(subject))
}

pub fn open_channels() -> #(trace.Subjects, trace.Channels) {
  let #(ledger_subject, ledger_ref) = new_channel()
  let #(progress_subject, progress_ref) = new_channel()
  let #(events_subject, events_ref) = new_channel()
  #(
    trace.Subjects(
      ledger: ledger_subject,
      progress: progress_subject,
      events: events_subject,
    ),
    trace.Channels(
      ledger: ledger_ref,
      progress: progress_ref,
      events: events_ref,
    ),
  )
}

pub fn expect(subject: process.Subject(a)) -> a {
  let assert Ok(message) = process.receive(subject, 2000)
  message
}

pub fn expect_many(subject: process.Subject(a), count: Int) -> List(a) {
  collect(subject, count, [])
}

pub fn expect_silent(subject: process.Subject(a)) -> Bool {
  case process.receive(subject, 0) {
    Ok(_) -> False
    Error(_) -> True
  }
}

fn collect(
  subject: process.Subject(a),
  remaining: Int,
  acc: List(a),
) -> List(a) {
  case remaining {
    0 -> list.reverse(acc)
    _ -> collect(subject, remaining - 1, [expect(subject), ..acc])
  }
}
