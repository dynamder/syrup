//// Human-runnable example of the cane runtime from an independent
//// consumer package.
////
//// Run with `gleam run` from `cane_example/`. Every scenario collects its
//// effects through subjects created in `main`, so the printed output is
//// deterministic and keeps a fixed order.

import cane/component/id
import cane/component/peer
import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/core
import cane/effect as eff
import cane/key.{
  type KeySchema, default_namespace, key_schema, named_namespace,
  namespace_label,
}
import cane/runtime/process as cane_process
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/option.{None, Some}
import gleam/result

type EventReport {
  DependencyAddedReport(key: String, call_result: String)
  DependencyRemovedReport(key: String)
}

fn decode_string(data: dynamic.Dynamic) -> Result(String, String) {
  decode.run(data, decode.string)
  |> result.map_error(fn(_: List(decode.DecodeError)) -> String {
    "expected string"
  })
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}

fn new_channel() -> #(process.Subject(a), cane_process.ActorRef(a)) {
  let subject = process.new_subject()
  #(subject, cane_process.coerce_ref(subject))
}

fn receive_report(subject: process.Subject(a)) -> a {
  let assert Ok(message) = process.receive(subject, 2000)
  message
}

fn value_provider(schema: KeySchema, value: a) -> eff.ComponentSchema {
  cs.new("provider-" <> namespace_label(schema.namespace) <> "-" <> schema.name)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, value) })
    Nil
  })
  |> cs.build()
}

fn read_provider(
  schema: KeySchema,
  value: String,
  report: cane_process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("service-" <> value)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.operation(
    schema,
    "get",
    cs.read(fn(current: Value) {
      cane_process.send(report, value)
      Ok(current)
    }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, value) })
    Nil
  })
  |> cs.build()
}

fn peer_service(schema: KeySchema, value: String) -> eff.ComponentSchema {
  cs.new("peer-service-" <> schema.name)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.operation(schema, "read", cs.read(fn(current: Value) { Ok(current) }))
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, value) })
    Nil
  })
  |> cs.build()
}

fn failing_service(schema: KeySchema) -> eff.ComponentSchema {
  cs.new("failing-service-" <> schema.name)
  |> cs.in_namespace(schema.namespace)
  |> cs.provides([schema])
  |> cs.operation(
    schema,
    "explode",
    cs.read(fn(_current: Value) { Error("optional provider failed") }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(schema, "present") })
    Nil
  })
  |> cs.build()
}

fn observer(service: KeySchema, observed: KeySchema) -> eff.ComponentSchema {
  cs.new("observer")
  |> cs.in_namespace(observed.namespace)
  |> cs.required([service])
  |> cs.provides([observed])
  |> cs.start(fn(handle: Handle) -> Nil {
    let feedback =
      yield(handle, fn() { eff.Call(service.name, "get", dynamic.nil()) })
    case eff.decode_outcome(decode_string, feedback) {
      Ok(text) -> {
        let _ = yield(handle, fn() { eff.provide(observed, text) })
        Nil
      }
      Error(_) -> {
        let _ = yield(handle, fn() { eff.Abort })
        Nil
      }
    }
  })
  |> cs.build()
}

fn instantiate_child(
  child: eff.ComponentSchema,
  report: cane_process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("parent")
  |> cs.start(fn(handle: Handle) -> Nil {
    let feedback = yield(handle, fn() { eff.Instantiate(child) })
    case feedback {
      eff.Component(child_id) -> {
        cane_process.send(report, id.format(child_id))
        Nil
      }
      _ -> {
        let _ = yield(handle, fn() { eff.Abort })
        Nil
      }
    }
  })
  |> cs.build()
}

fn peer_outcome_text(result: Result(Value, String)) -> String {
  case result {
    Ok(outcome) ->
      case decode_string(outcome) {
        Ok(text) -> "Ok(" <> text <> ")"
        Error(reason) -> "decode-error(" <> reason <> ")"
      }
    Error(reason) -> "Error(" <> reason <> ")"
  }
}

fn optional_consumer(
  optional_key: KeySchema,
  own_key: KeySchema,
  reports: cane_process.ActorRef(EventReport),
) -> eff.ComponentSchema {
  cs.new("optional-consumer")
  |> cs.optional([optional_key])
  |> cs.provides([own_key])
  |> cs.on_event(fn(event: peer.Event) -> Nil {
    case event {
      peer.DependencyAdded(key, provider_peer) ->
        cane_process.send(
          reports,
          DependencyAddedReport(
            key: key,
            call_result: peer_outcome_text(peer.call(
              provider_peer,
              key,
              "read",
              dynamic.nil(),
            )),
          ),
        )
      peer.DependencyRemoved(key) ->
        cane_process.send(reports, DependencyRemovedReport(key: key))
    }
  })
  |> cs.start(fn(handle: Handle) -> Nil {
    let _ = yield(handle, fn() { eff.provide(own_key, "alive") })
    Nil
  })
  |> cs.build()
}

fn failure_tolerant_consumer(
  optional_key: KeySchema,
  own_key: KeySchema,
  feedbacks: cane_process.ActorRef(String),
) -> eff.ComponentSchema {
  cs.new("failure-tolerant")
  |> cs.optional([optional_key])
  |> cs.provides([own_key])
  |> cs.start(fn(handle: Handle) -> Nil {
    let feedback =
      yield(handle, fn() {
        eff.Call(optional_key.name, "explode", dynamic.nil())
      })
    let text = case feedback {
      eff.Unavailable(reason) -> "Unavailable(" <> reason <> ")"
      eff.Value(_) -> "Value"
      eff.Component(_) -> "Component"
      eff.Custom(_) -> "Custom"
      eff.Nothing -> "Nothing"
    }
    cane_process.send(feedbacks, text)
    let _ = yield(handle, fn() { eff.provide(own_key, "alive") })
    Nil
  })
  |> cs.build()
}

fn insert(
  runtime: core.CoreHandle,
  schema: eff.ComponentSchema,
) -> id.ComponentId {
  let assert Ok(outcome) = core.insert(runtime, None, schema)
  assert outcome.errors == []
  outcome.value
}

fn lookup_value(
  decoder: fn(Value) -> Result(a, String),
  runtime: core.CoreHandle,
  caller: id.ComponentId,
  key_name: String,
) -> a {
  let assert Ok(outcome) = core.lookup(runtime, caller, key_name)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  let assert Ok(decoded) = decoder(value)
  decoded
}

pub fn main() -> Nil {
  io.println("=== cane example ===")
  let assert Ok(runtime) = core.start()

  let assert Ok(greeting) = key_schema(default_namespace(), "greeting", ["get"])
  let assert Ok(greeting_observed) =
    key_schema(default_namespace(), "greeting_observed", [])
  let #(_greeting_subject, greeting_report) = new_channel()
  let _ = insert(runtime, read_provider(greeting, "hello", greeting_report))
  let observer_id = insert(runtime, observer(greeting, greeting_observed))
  let observed =
    lookup_value(decode_string, runtime, observer_id, greeting_observed.name)
  io.println(
    "[typed contract] namespace="
    <> namespace_label(greeting.namespace)
    <> " key="
    <> greeting.name,
  )
  let custom_decoded = case
    eff.decode_outcome(decode_string, eff.Custom(dynamic.string("hello")))
  {
    Error(_) -> False
    Ok(_) -> True
  }
  io.println(
    "[typed contract] custom-outcome-decoded=" <> bool_text(custom_decoded),
  )
  io.println("[provider+call] observer=" <> observed)

  let assert Ok(child_space) = named_namespace("child-space")
  let assert Ok(child_value_key) =
    key_schema(child_space, "child_value", ["get"])
  let assert Ok(child_observed_key) =
    key_schema(child_space, "child_observed", [])
  let #(_child_reads_subject, child_reads) = new_channel()
  let child_schema = read_provider(child_value_key, "child-ok", child_reads)
  let #(child_report_subject, child_report) = new_channel()
  let _ = insert(runtime, instantiate_child(child_schema, child_report))
  let child_observer_id =
    insert(runtime, observer(child_value_key, child_observed_key))
  let child_value =
    lookup_value(
      decode_string,
      runtime,
      child_observer_id,
      child_observed_key.name,
    )
  let child_label = receive_report(child_report_subject)
  io.println("[dynamic child] id=" <> child_label <> " value=" <> child_value)

  let assert Ok(tenant_a) = named_namespace("tenant-a")
  let assert Ok(tenant_b) = named_namespace("tenant-b")
  let assert Ok(contract_a) = key_schema(tenant_a, "db", [])
  let assert Ok(contract_b) = key_schema(tenant_b, "db", [])
  let _ = insert(runtime, value_provider(contract_a, "A"))
  let _ = insert(runtime, value_provider(contract_b, "B"))
  let dep_a =
    insert(
      runtime,
      cs.new("dep-a")
        |> cs.in_namespace(tenant_a)
        |> cs.required([contract_a])
        |> cs.build(),
    )
  let dep_b =
    insert(
      runtime,
      cs.new("dep-b")
        |> cs.in_namespace(tenant_b)
        |> cs.required([contract_b])
        |> cs.build(),
    )
  let seen_a = lookup_value(decode_string, runtime, dep_a, "db")
  let seen_b = lookup_value(decode_string, runtime, dep_b, "db")
  io.println(
    "[namespace isolation] tenant-a=" <> seen_a <> " tenant-b=" <> seen_b,
  )

  let #(reads_subject, reads) = new_channel()
  let assert Ok(backend) = key_schema(default_namespace(), "backend", ["get"])
  let assert Ok(backend_seen) =
    key_schema(default_namespace(), "backend_seen", [])
  let old_id = insert(runtime, read_provider(backend, "v1", reads))
  let backend_observer = insert(runtime, observer(backend, backend_seen))
  let before =
    lookup_value(decode_string, runtime, backend_observer, backend_seen.name)
  assert receive_report(reads_subject) == "v1"
  let assert Ok(replaced) =
    core.replace(runtime, old_id, read_provider(backend, "v2", reads))
  assert replaced.errors == []
  let after =
    lookup_value(decode_string, runtime, backend_observer, backend_seen.name)
  assert receive_report(reads_subject) == "v2"
  let old_removed = case core.lookup(runtime, old_id, "backend") {
    Error(_) -> True
    Ok(_) -> False
  }
  io.println(
    "[replacement] before="
    <> before
    <> " after="
    <> after
    <> " old-removed="
    <> bool_text(old_removed),
  )

  let assert Ok(late_optional) =
    key_schema(default_namespace(), "late_optional", ["read"])
  let assert Ok(late_own) = key_schema(default_namespace(), "late_own", [])
  let #(event_subject, event_reports) = new_channel()
  let late_consumer_id =
    insert(runtime, optional_consumer(late_optional, late_own, event_reports))
  let missing_own =
    lookup_value(decode_string, runtime, late_consumer_id, late_own.name)
  io.println("[optional missing] own=" <> missing_own)

  let late_provider_id =
    insert(runtime, peer_service(late_optional, "late-value"))
  case receive_report(event_subject) {
    DependencyAddedReport(key, call_result) -> {
      io.println("[optional added] event=DependencyAdded key=" <> key)
      io.println("[peer call] result=" <> call_result)
    }
    DependencyRemovedReport(key) ->
      io.println("[optional added] unexpected=removed key=" <> key)
  }

  let assert Ok(retired) = core.retire(runtime, late_provider_id)
  assert retired.errors == []
  let removed_key = case receive_report(event_subject) {
    DependencyRemovedReport(key) -> key
    DependencyAddedReport(key, _) -> "unexpected-added:" <> key
  }
  let still_own =
    lookup_value(decode_string, runtime, late_consumer_id, late_own.name)
  io.println(
    "[optional removed] event=DependencyRemoved key="
    <> removed_key
    <> " own="
    <> still_own,
  )

  let assert Ok(failing_optional) =
    key_schema(default_namespace(), "failing_optional", ["explode"])
  let assert Ok(tolerant_own) =
    key_schema(default_namespace(), "tolerant_own", [])
  let _ = insert(runtime, failing_service(failing_optional))
  let #(feedback_subject, feedback_ref) = new_channel()
  let tolerant_id =
    insert(
      runtime,
      failure_tolerant_consumer(failing_optional, tolerant_own, feedback_ref),
    )
  let feedback_text = receive_report(feedback_subject)
  let tolerant_value =
    lookup_value(decode_string, runtime, tolerant_id, tolerant_own.name)
  io.println(
    "[optional failure] feedback="
    <> feedback_text
    <> " component="
    <> tolerant_value,
  )

  io.println("=== example complete ===")
  Nil
}
