//// Metrics provider: a counter endpoint used as the service's optional
//// dependency, optionally failing every record call.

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

pub type MetricsMode {
  Healthy
  Failing(reason: String)
}

pub fn schema(
  tenant: String,
  mode: MetricsMode,
  channels: trace.Channels,
) -> eff.ComponentSchema {
  let contract = contracts.metrics(tenant)
  cs.new("metrics-" <> tenant)
  |> cs.in_namespace(contracts.namespace(tenant))
  |> cs.provides([contract])
  |> cs.operation(
    contract,
    "record",
    cs.write(fn(arg, current) { record_metric(mode, arg, current) }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    cane_process.send(
      channels.metrics,
      trace.MetricsStarted(tenant: tenant, mode: mode_label(mode)),
    )
    let _ =
      yield(handle, fn() {
        trace.teardown_marker(fn() {
          cane_process.send(
            channels.metrics,
            trace.MetricsStopped(tenant: tenant, mode: mode_label(mode)),
          )
        })
      })
    let _ = yield(handle, fn() { eff.provide(contract, 0) })
    Nil
  })
  |> cs.build()
}

fn record_metric(
  mode: MetricsMode,
  arg: Value,
  current: Value,
) -> Result(#(Value, Value), String) {
  use _name <- result.try(decode_metric_name(arg))
  use count <- result.try(decode_count(current))
  case mode {
    Healthy -> {
      let next = count + 1
      Ok(#(cane_process.to_dynamic(next), dynamic.int(next)))
    }
    Failing(reason) -> Error(reason)
  }
}

fn decode_metric_name(arg: Value) -> Result(String, String) {
  decode.run(arg, decode.string)
  |> result.map_error(fn(_) { "expected string metric name" })
}

fn decode_count(current: Value) -> Result(Int, String) {
  decode.run(current, decode.int)
  |> result.map_error(fn(_) { "expected int metric count" })
}

fn mode_label(mode: MetricsMode) -> String {
  case mode {
    Healthy -> "healthy"
    Failing(_) -> "failing"
  }
}
