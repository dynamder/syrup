//// Logger provider: initializes the log directory and file with undo cleanup,
//// then appends numbered lines through the log contract.

import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane/key.{type KeySchema}
import cane/runtime/process as cane_process
import cane_example/contracts
import cane_example/trace
import cane_example/workspace
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/result

pub type Sink =
  #(String, Int)

pub fn decode_sink(value: Value) -> Result(Sink, String) {
  decode.run(value, sink_decoder())
  |> result.map_error(fn(_) { "expected log sink binding" })
}

fn sink_decoder() -> decode.Decoder(Sink) {
  decode.then(decode.at([0], decode.string), fn(path) {
    decode.map(decode.at([1], decode.int), fn(sequence) { #(path, sequence) })
  })
}

pub fn schema(tenant: String, channels: trace.Channels) -> eff.ComponentSchema {
  let settings = contracts.settings(tenant)
  let contract = contracts.log(tenant)
  cs.new("logger-" <> tenant)
  |> cs.in_namespace(contracts.namespace(tenant))
  |> cs.required([settings])
  |> cs.provides([contract])
  |> cs.operation(
    contract,
    "append",
    cs.write(fn(arg, current) { append_line(tenant, arg, current, channels) }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    run(handle, tenant, settings, contract, channels)
  })
  |> cs.build()
}

fn append_line(
  tenant: String,
  arg: Value,
  current: Value,
  channels: trace.Channels,
) -> Result(#(Value, Value), String) {
  use line <- result.try(decode_line(arg))
  use sink <- result.try(decode_sink(current))
  let #(path, sequence) = sink
  let content = int.to_string(sequence) <> ": " <> line <> "\n"
  case workspace.append_file(path, content) {
    Error(reason) -> Error(reason)
    Ok(Nil) -> {
      cane_process.send(
        channels.logger,
        trace.LoggerAppended(tenant: tenant, seq: sequence, line: line),
      )
      Ok(#(
        cane_process.to_dynamic(#(path, sequence + 1)),
        dynamic.int(sequence),
      ))
    }
  }
}

fn decode_line(arg: Value) -> Result(String, String) {
  decode.run(arg, decode.string)
  |> result.map_error(fn(_) { "expected string log line" })
}

fn run(
  handle: Handle,
  tenant: String,
  settings: KeySchema,
  contract: KeySchema,
  channels: trace.Channels,
) -> Nil {
  let log_dir = fetch_setting(handle, tenant, settings, "log_dir", channels)
  let log_file = fetch_setting(handle, tenant, settings, "log_file", channels)
  let _ =
    yield(handle, fn() {
      trace.teardown_marker(fn() {
        cane_process.send(channels.logger, trace.LoggerStopped(tenant: tenant))
      })
    })
  let dir_feedback =
    yield(handle, fn() {
      eff.RunCustom(fn() -> dynamic.Dynamic {
        create_log_dir(tenant, log_dir, channels)
      })
    })
  case dir_feedback {
    eff.Custom(_) ->
      cane_process.send(
        channels.logger,
        trace.LoggerDirCreated(tenant: tenant, path: log_dir),
      )
    _ -> abort(handle)
  }
  let path = workspace.log_file_path(log_dir, log_file)
  let file_feedback =
    yield(handle, fn() {
      eff.RunCustom(fn() -> dynamic.Dynamic {
        create_log_file(tenant, path, channels)
      })
    })
  case file_feedback {
    eff.Custom(_) ->
      cane_process.send(
        channels.logger,
        trace.LoggerFileCreated(tenant: tenant, path: path),
      )
    _ -> abort(handle)
  }
  let _ = yield(handle, fn() { eff.provide(contract, #(path, 1)) })
  Nil
}

fn fetch_setting(
  handle: Handle,
  tenant: String,
  settings: KeySchema,
  name: String,
  channels: trace.Channels,
) -> String {
  let feedback =
    yield(handle, fn() { eff.Call(settings.name, "get", dynamic.string(name)) })
  case eff.decode_outcome(decode_string_value, feedback) {
    Ok(value) -> value
    Error(reason) ->
      trace.fail(
        error_sender(tenant, channels),
        "settings.get " <> name <> ": " <> reason,
      )
  }
}

fn decode_string_value(value: Value) -> Result(String, String) {
  decode.run(value, decode.string)
  |> result.map_error(fn(_) { "expected string value" })
}

fn create_log_dir(
  tenant: String,
  log_dir: String,
  channels: trace.Channels,
) -> dynamic.Dynamic {
  case workspace.ensure_dir(log_dir) {
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
    Ok(Nil) -> {
      eff.register_undo(fn() { undo_delete_dir(channels, tenant, log_dir) })
      cane_process.to_dynamic(Nil)
    }
  }
}

fn create_log_file(
  tenant: String,
  path: String,
  channels: trace.Channels,
) -> dynamic.Dynamic {
  case workspace.write_file(path, "") {
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
    Ok(Nil) -> {
      eff.register_undo(fn() { undo_delete_file(channels, tenant, path) })
      cane_process.to_dynamic(Nil)
    }
  }
}

fn undo_delete_file(
  channels: trace.Channels,
  tenant: String,
  path: String,
) -> Nil {
  case workspace.remove_file(path) {
    Ok(Nil) ->
      cane_process.send(
        channels.logger,
        trace.LoggerFileRemoved(tenant: tenant, path: path),
      )
    Error(reason) -> undo_error(channels, tenant, path, reason)
  }
}

fn undo_delete_dir(
  channels: trace.Channels,
  tenant: String,
  path: String,
) -> Nil {
  case workspace.remove_dir(path) {
    Ok(Nil) ->
      cane_process.send(
        channels.logger,
        trace.LoggerDirRemoved(tenant: tenant, path: path),
      )
    Error(reason) -> undo_error(channels, tenant, path, reason)
  }
}

fn undo_error(
  channels: trace.Channels,
  tenant: String,
  path: String,
  reason: String,
) -> Nil {
  trace.fail(
    fn(reason) {
      cane_process.send(
        channels.logger,
        trace.LoggerUndoError(tenant: tenant, path: path, reason: reason),
      )
    },
    reason,
  )
}

fn error_sender(tenant: String, channels: trace.Channels) -> fn(String) -> Nil {
  fn(reason) {
    cane_process.send(
      channels.logger,
      trace.LoggerError(tenant: tenant, reason: reason),
    )
  }
}

fn abort(handle: Handle) -> a {
  let _ = yield(handle, fn() { eff.Abort })
  panic as { "terminal yield returned" }
}
