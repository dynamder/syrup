//// Configuration provider: reads layered config files during initialization,
//// writes an effective snapshot with undo cleanup, and serves the settings
//// contract.

import cane/component/schema as cs
import cane/component/symbol_table.{type Value}
import cane/component/yield.{type Handle, yield}
import cane/effect as eff
import cane/key.{type KeySchema}
import cane/runtime/process as cane_process
import cane_example/contracts
import cane_example/settings
import cane_example/trace
import cane_example/workspace
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleam/result

pub fn schema(tenant: String, channels: trace.Channels) -> eff.ComponentSchema {
  let contract = contracts.settings(tenant)
  cs.new("config-" <> tenant)
  |> cs.in_namespace(contracts.namespace(tenant))
  |> cs.provides([contract])
  |> cs.operation(
    contract,
    "get",
    cs.write(fn(arg, current) {
      handle_query("get", arg, current, settings.get)
    }),
  )
  |> cs.operation(
    contract,
    "describe",
    cs.write(fn(arg, current) {
      handle_query("describe", arg, current, settings.describe)
    }),
  )
  |> cs.start(fn(handle: Handle) -> Nil {
    run(handle, tenant, contract, channels)
  })
  |> cs.build()
}

fn handle_query(
  op: String,
  arg: Value,
  current: Value,
  query: fn(settings.Settings, String) -> Result(String, String),
) -> Result(#(Value, Value), String) {
  use key <- result.try(decode_key_arg(op, arg))
  use merged <- result.try(settings.decode(current))
  case query(merged, key) {
    Ok(answer) -> Ok(#(current, cane_process.to_dynamic(answer)))
    Error(reason) -> Error(reason)
  }
}

fn decode_key_arg(op: String, arg: Value) -> Result(String, String) {
  decode.run(arg, decode.string)
  |> result.map_error(fn(_) { "expected string key argument for " <> op })
}

fn run(
  handle: Handle,
  tenant: String,
  contract: KeySchema,
  channels: trace.Channels,
) -> Nil {
  let initial = settings.defaults()
  let merged = merge_layer(handle, tenant, settings.System, initial, channels)
  let merged = merge_layer(handle, tenant, settings.User, merged, channels)
  let merged = merge_layer(handle, tenant, settings.Project, merged, channels)
  write_snapshot(handle, tenant, merged, channels)
  let _ = yield(handle, fn() { eff.provide(contract, settings.encode(merged)) })
  Nil
}

fn merge_layer(
  handle: Handle,
  tenant: String,
  layer: settings.Layer,
  current: settings.Settings,
  channels: trace.Channels,
) -> settings.Settings {
  let path = workspace.layer_path(tenant, layer)
  let feedback =
    yield(handle, fn() {
      eff.RunCustom(fn() -> Dynamic { read_layer(path, tenant, channels) })
    })
  case feedback {
    eff.Custom(value) ->
      case decode.run(value, decode.dict(decode.string, decode.string)) {
        Ok(entries) -> {
          cane_process.send(
            channels.config,
            trace.ConfigLayer(
              tenant: tenant,
              layer: settings.layer_label(layer),
              keys: dict.size(entries),
              path: path,
            ),
          )
          settings.merge_layer(current, layer, entries)
        }
        Error(_) -> abort(handle)
      }
    _ -> abort(handle)
  }
}

fn read_layer(
  path: String,
  tenant: String,
  channels: trace.Channels,
) -> Dynamic {
  case workspace.read_optional(path) {
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
    Ok(None) -> cane_process.to_dynamic(dict.new())
    Ok(Some(content)) ->
      case settings.parse_layer(content, path) {
        Ok(entries) -> cane_process.to_dynamic(entries)
        Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
      }
  }
}

fn write_snapshot(
  handle: Handle,
  tenant: String,
  merged: settings.Settings,
  channels: trace.Channels,
) -> Nil {
  let path = workspace.snapshot_path(tenant)
  let feedback =
    yield(handle, fn() {
      eff.RunCustom(fn() -> Dynamic {
        write_snapshot_files(tenant, path, merged, channels)
        cane_process.to_dynamic(Nil)
      })
    })
  case feedback {
    eff.Custom(_) ->
      cane_process.send(
        channels.config,
        trace.ConfigSnapshotWritten(tenant: tenant, path: path),
      )
    _ -> abort(handle)
  }
}

fn write_snapshot_files(
  tenant: String,
  path: String,
  merged: settings.Settings,
  channels: trace.Channels,
) -> Nil {
  let tenant_directory = workspace.tenant_dir(tenant)
  case workspace.is_dir(tenant_directory) {
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
    Ok(True) -> Nil
    Ok(False) ->
      case workspace.ensure_dir(tenant_directory) {
        Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
        Ok(Nil) ->
          eff.register_undo(fn() {
            undo_remove_dir(channels, tenant, tenant_directory)
          })
      }
  }
  case workspace.write_file(path, settings.snapshot(merged)) {
    Ok(Nil) ->
      eff.register_undo(fn() { undo_remove_file(channels, tenant, path) })
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
  }
}

fn undo_remove_file(
  channels: trace.Channels,
  tenant: String,
  path: String,
) -> Nil {
  case workspace.remove_file(path) {
    Ok(Nil) ->
      cane_process.send(
        channels.config,
        trace.ConfigSnapshotRemoved(tenant: tenant, path: path),
      )
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
  }
}

fn undo_remove_dir(
  channels: trace.Channels,
  tenant: String,
  path: String,
) -> Nil {
  case workspace.remove_dir(path) {
    Ok(Nil) ->
      cane_process.send(
        channels.config,
        trace.ConfigDirRemoved(tenant: tenant, path: path),
      )
    Error(reason) -> trace.fail(error_sender(tenant, channels), reason)
  }
}

fn error_sender(tenant: String, channels: trace.Channels) -> fn(String) -> Nil {
  fn(reason) {
    cane_process.send(
      channels.config,
      trace.ConfigError(tenant: tenant, reason: reason),
    )
  }
}

fn abort(handle: Handle) -> a {
  let _ = yield(handle, fn() { eff.Abort })
  panic as { "terminal yield returned" }
}
