//// Dynamic child spawned by the service: calls the service `status`
//// operation when its required dependency appears.

import cane/component/peer
import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane/runtime/process as cane_process
import cane_example/contracts
import cane_example/trace
import gleam/dynamic
import gleam/dynamic/decode
import gleam/result

pub fn schema(tenant: String, channels: trace.Channels) -> eff.ComponentSchema {
  let service = contracts.service(tenant)
  cs.new("service-child-" <> tenant)
  |> cs.in_namespace(contracts.namespace(tenant))
  |> cs.required([service])
  |> cs.on_event(fn(event: peer.Event) -> Nil {
    case event {
      peer.DependencyAdded(key, provider) -> {
        let result = case peer.call(provider, key, "status", dynamic.nil()) {
          Ok(outcome) -> decode_string_outcome(outcome)
          Error(reason) -> Error(reason)
        }
        cane_process.send(
          channels.child,
          trace.ChildServiceCall(
            tenant: tenant,
            key: key,
            op: "status",
            result: result,
          ),
        )
      }
      peer.DependencyRemoved(_) -> Nil
    }
  })
  |> cs.start(fn(handle: Handle) -> Nil {
    cane_process.send(channels.child, trace.ChildStarted(tenant: tenant))
    let _ =
      yield(handle, fn() {
        trace.teardown_marker(fn() {
          cane_process.send(channels.child, trace.ChildStopped(tenant: tenant))
        })
      })
    Nil
  })
  |> cs.build()
}

fn decode_string_outcome(outcome: Value) -> Result(String, String) {
  decode.run(outcome, decode.string)
  |> result.map_error(fn(_) { "expected string outcome" })
}
