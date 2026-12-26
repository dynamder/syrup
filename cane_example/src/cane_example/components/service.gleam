//// Service component: logs a startup line, spawns its dynamic child, publishes
//// its binding, and reacts to dependency events through contracts.probe.

import cane/component/id
import cane/component/peer
import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane/key.{type KeySchema}
import cane/runtime/process as cane_process
import cane_example/components/child
import cane_example/contracts
import cane_example/trace
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/result

pub fn decode_service_binding(
  value: Value,
) -> Result(#(String, String), String) {
  decode.run(value, pair_decoder())
  |> result.map_error(fn(_) { "expected service binding" })
}

fn pair_decoder() -> decode.Decoder(#(String, String)) {
  decode.then(decode.at([0], decode.string), fn(first) {
    decode.map(decode.at([1], decode.string), fn(second) { #(first, second) })
  })
}

pub fn schema(tenant: String, channels: trace.Channels) -> eff.ComponentSchema {
  let log = contracts.log(tenant)
  let metrics = contracts.metrics(tenant)
  let service = contracts.service(tenant)
  cs.new("service-" <> tenant)
  |> cs.in_namespace(contracts.namespace(tenant))
  |> cs.required([log])
  |> cs.optional([metrics])
  |> cs.provides([service])
  |> cs.operation(
    service,
    "status",
    cs.write(fn(_arg, current) {
      case decode_service_binding(current) {
        Error(reason) -> Error(reason)
        Ok(#(service_tenant, child_label)) ->
          Ok(#(
            current,
            dynamic.string(
              "service=" <> service_tenant <> " child=" <> child_label,
            ),
          ))
      }
    }),
  )
  |> cs.on_event(fn(event: peer.Event) -> Nil {
    handle_event(event, tenant, channels)
  })
  |> cs.start(fn(handle: Handle) -> Nil {
    run(handle, tenant, log, service, channels)
  })
  |> cs.build()
}

fn run(
  handle: Handle,
  tenant: String,
  log: KeySchema,
  service: KeySchema,
  channels: trace.Channels,
) -> Nil {
  let startup_line = "service started tenant=" <> tenant
  let feedback =
    yield(handle, fn() {
      eff.Call(log.name, "append", dynamic.string(startup_line))
    })
  let startup_seq = case eff.decode_outcome(decode_int_value, feedback) {
    Ok(seq) -> seq
    Error(reason) ->
      trace.fail(
        fn(reason) {
          cane_process.send(
            channels.service,
            trace.ServiceError(tenant: tenant, reason: reason),
          )
        },
        reason,
      )
  }
  cane_process.send(
    channels.service,
    trace.ServiceInit(tenant: tenant, seq: startup_seq),
  )
  let _ =
    yield(handle, fn() {
      trace.teardown_marker(fn() {
        cane_process.send(
          channels.service,
          trace.ServiceStopped(tenant: tenant),
        )
      })
    })
  let spawned =
    yield(handle, fn() { eff.Instantiate(child.schema(tenant, channels)) })
  let child_label = case spawned {
    eff.Component(child) -> id.format(child)
    _ -> abort(handle)
  }
  cane_process.send(
    channels.service,
    trace.ServiceChildSpawned(tenant: tenant, child: child_label),
  )
  let _ = yield(handle, fn() { eff.provide(service, #(tenant, child_label)) })
  Nil
}

fn decode_int_value(value: Value) -> Result(Int, String) {
  decode.run(value, decode.int)
  |> result.map_error(fn(_) { "expected int outcome" })
}

fn handle_event(
  event: peer.Event,
  tenant: String,
  channels: trace.Channels,
) -> Nil {
  case event {
    peer.DependencyAdded(key, provider) ->
      case contracts.probe(tenant, key) {
        Ok(contracts.Probe(op: op, arg: arg)) -> {
          let result = case peer.call(provider, key, op, arg) {
            Ok(outcome) -> decode_int_outcome(outcome)
            Error(reason) -> Error(reason)
          }
          cane_process.send(
            channels.service,
            trace.ServiceDependencyAdded(
              tenant: tenant,
              key: key,
              op: op,
              result: result,
            ),
          )
        }
        Error(reason) ->
          cane_process.send(
            channels.service,
            trace.ServiceDependencyAdded(
              tenant: tenant,
              key: key,
              op: "none",
              result: Error(reason),
            ),
          )
      }
    peer.DependencyRemoved(key) ->
      cane_process.send(
        channels.service,
        trace.ServiceDependencyRemoved(tenant: tenant, key: key),
      )
  }
}

fn decode_int_outcome(outcome: Value) -> Result(String, String) {
  decode_int_value(outcome)
  |> result.map(int.to_string)
}

fn abort(handle: Handle) -> a {
  let _ = yield(handle, fn() { eff.Abort })
  panic as { "terminal yield returned" }
}
