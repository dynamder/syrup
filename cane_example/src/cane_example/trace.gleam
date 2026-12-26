//// Trace messages emitted by components, channel bundles, and single-line
//// rendering for the main process.

import cane/effect as eff
import cane/runtime/process as cane_process
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int

pub type Message {
  ConfigLayer(tenant: String, layer: String, keys: Int, path: String)
  ConfigSnapshotWritten(tenant: String, path: String)
  ConfigSnapshotRemoved(tenant: String, path: String)
  ConfigDirRemoved(tenant: String, path: String)
  ConfigError(tenant: String, reason: String)
  LoggerDirCreated(tenant: String, path: String)
  LoggerFileCreated(tenant: String, path: String)
  LoggerFileRemoved(tenant: String, path: String)
  LoggerDirRemoved(tenant: String, path: String)
  LoggerStopped(tenant: String)
  LoggerAppended(tenant: String, seq: Int, line: String)
  LoggerError(tenant: String, reason: String)
  LoggerUndoError(tenant: String, path: String, reason: String)
  ServiceInit(tenant: String, seq: Int)
  ServiceChildSpawned(tenant: String, child: String)
  ServiceStopped(tenant: String)
  ServiceError(tenant: String, reason: String)
  ServiceDependencyAdded(
    tenant: String,
    key: String,
    op: String,
    result: Result(String, String),
  )
  ServiceDependencyRemoved(tenant: String, key: String)
  ChildStarted(tenant: String)
  ChildStopped(tenant: String)
  ChildServiceCall(
    tenant: String,
    key: String,
    op: String,
    result: Result(String, String),
  )
  MetricsStarted(tenant: String, mode: String)
  MetricsStopped(tenant: String, mode: String)
}

pub type Channels {
  Channels(
    config: cane_process.ActorRef(Message),
    logger: cane_process.ActorRef(Message),
    service: cane_process.ActorRef(Message),
    child: cane_process.ActorRef(Message),
    metrics: cane_process.ActorRef(Message),
  )
}

pub type Subjects {
  Subjects(
    config: process.Subject(Message),
    logger: process.Subject(Message),
    service: process.Subject(Message),
    child: process.Subject(Message),
    metrics: process.Subject(Message),
  )
}

pub fn render(message: Message) -> String {
  case message {
    ConfigLayer(tenant, layer, keys, path) ->
      "[config] layer tenant="
      <> tenant
      <> " layer="
      <> layer
      <> " keys="
      <> int.to_string(keys)
      <> " path="
      <> path
    ConfigSnapshotWritten(tenant, path) ->
      "[config] snapshot written tenant=" <> tenant <> " path=" <> path
    ConfigSnapshotRemoved(tenant, path) ->
      "[config] undo delete-snapshot tenant=" <> tenant <> " path=" <> path
    ConfigDirRemoved(tenant, path) ->
      "[config] undo delete-tenant-dir tenant=" <> tenant <> " path=" <> path
    ConfigError(tenant, reason) ->
      "[config] error tenant=" <> tenant <> " reason=" <> reason
    LoggerDirCreated(tenant, path) ->
      "[logger] init created-dir tenant=" <> tenant <> " path=" <> path
    LoggerFileCreated(tenant, path) ->
      "[logger] init created-file tenant=" <> tenant <> " path=" <> path
    LoggerFileRemoved(tenant, path) ->
      "[logger] undo delete-file tenant=" <> tenant <> " path=" <> path
    LoggerDirRemoved(tenant, path) ->
      "[logger] undo delete-dir tenant=" <> tenant <> " path=" <> path
    LoggerStopped(tenant) -> "[logger] undo stopped tenant=" <> tenant
    LoggerAppended(tenant, seq, line) ->
      "[logger] append tenant="
      <> tenant
      <> " seq="
      <> int.to_string(seq)
      <> " line="
      <> line
    LoggerError(tenant, reason) ->
      "[logger] error tenant=" <> tenant <> " reason=" <> reason
    LoggerUndoError(tenant, path, reason) ->
      "[logger] undo-error tenant="
      <> tenant
      <> " path="
      <> path
      <> " reason="
      <> reason
    ServiceInit(tenant, seq) ->
      "[service] init tenant="
      <> tenant
      <> " startup-log-seq="
      <> int.to_string(seq)
    ServiceChildSpawned(tenant, child) ->
      "[service] child spawned tenant=" <> tenant <> " child=" <> child
    ServiceStopped(tenant) -> "[service] undo stopped tenant=" <> tenant
    ServiceError(tenant, reason) ->
      "[service] error tenant=" <> tenant <> " reason=" <> reason
    ServiceDependencyAdded(tenant, key, op, result) ->
      "[service] dependency added tenant="
      <> tenant
      <> " key="
      <> key
      <> " op="
      <> op
      <> " result="
      <> result_text(result)
    ServiceDependencyRemoved(tenant, key) ->
      "[service] dependency removed tenant="
      <> tenant
      <> " key="
      <> key
      <> " action=degraded"
    ChildStarted(tenant) -> "[child] init tenant=" <> tenant
    ChildStopped(tenant) -> "[child] undo stopped tenant=" <> tenant
    ChildServiceCall(tenant, key, op, result) ->
      "[child] dependency added tenant="
      <> tenant
      <> " key="
      <> key
      <> " op="
      <> op
      <> " result="
      <> result_text(result)
    MetricsStarted(tenant, mode) ->
      "[metrics] init tenant=" <> tenant <> " mode=" <> mode
    MetricsStopped(tenant, mode) ->
      "[metrics] undo stopped tenant=" <> tenant <> " mode=" <> mode
  }
}

fn result_text(result: Result(String, String)) -> String {
  case result {
    Ok(value) -> "ok(" <> value <> ")"
    Error(reason) -> "error(" <> reason <> ")"
  }
}

/// Registers an undo-only custom op. Yield it before any resource cleanup so
/// its undo runs last when the component unloads.
pub fn teardown_marker(send: fn() -> Nil) -> eff.EffectOp {
  eff.RunCustom(fn() -> Dynamic {
    eff.register_undo(send)
    cane_process.to_dynamic(Nil)
  })
}

/// Sends a readable error trace, then fails with that reason so committed
/// resources are unwound in reverse order.
pub fn fail(send: fn(String) -> Nil, reason: String) -> a {
  send(reason)
  panic as { reason }
}
