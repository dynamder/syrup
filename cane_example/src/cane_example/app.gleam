//// Scenario orchestration: one private function per stage, run serially.

import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{type Value}
import cane/effect as eff
import cane/runtime/process as cane_process
import cane_example/components/config
import cane_example/components/logger
import cane_example/components/metrics
import cane_example/components/service
import cane_example/runtime
import cane_example/settings
import cane_example/trace
import cane_example/workspace
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string

type Tenant {
  Tenant(
    tenant: String,
    config_id: ComponentId,
    logger_id: ComponentId,
    service_id: ComponentId,
  )
}

pub fn run(rt: runtime.Runtime) -> Nil {
  let #(subjects, channels) = runtime.open_channels()
  setup_fixtures()
  contract_self_check()
  let tenant_a = bootstrap_tenant_a(rt, subjects, channels)
  let tenant_b = bootstrap_tenant_b(rt, subjects, channels, tenant_a)
  runtime_peer_logs(rt, tenant_a)
  let tenant_a = optional_dependency_late(rt, subjects, channels, tenant_a)
  let tenant_a = optional_dependency_failure(rt, subjects, channels, tenant_a)
  let tenant_a = hot_config_update(rt, subjects, channels, tenant_a)
  broken_config_layer(rt, subjects, channels)
  init_failure_rollback(rt, subjects, channels)
  dynamic_child_component(rt, tenant_a, tenant_b)
  shutdown(rt, subjects, tenant_a, tenant_b)
  Nil
}

fn setup_fixtures() -> Nil {
  ensure_ok(
    workspace.write_layer(
      "tenant-a",
      settings.System,
      config_text([
        "# system layer",
        "log_dir = build/workspace/tenant-a/logs",
        "log_level = warn",
        "retention_days = 30",
      ]),
    ),
    "write tenant-a system layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-a",
      settings.User,
      config_text(["log_level = error", "log_file = tenant-a.log"]),
    ),
    "write tenant-a user layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-a",
      settings.Project,
      config_text(["log_level = debug", "retention_days = 7"]),
    ),
    "write tenant-a project layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-b",
      settings.System,
      config_text([
        "log_dir = build/workspace/tenant-b/logs",
        "retention_days = 21",
      ]),
    ),
    "write tenant-b system layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-b",
      settings.User,
      config_text(["log_level = warn"]),
    ),
    "write tenant-b user layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-fail",
      settings.System,
      config_text(["log_dir = build/workspace/logs-occupied"]),
    ),
    "write tenant-fail system layer",
  )
  ensure_ok(
    workspace.write_layer(
      "tenant-bad",
      settings.Project,
      config_text([
        "# project layer",
        "log_level = debug",
        "missing-separator",
      ]),
    ),
    "write tenant-bad project layer",
  )
  ensure_ok(
    workspace.write_file(
      workspace.root <> "/logs-occupied",
      "occupied-by-a-file\n",
    ),
    "write tenant-fail fixture file",
  )
  io.println("[setup] config-layers=7 fixtures=1 path=build/workspace")
}

fn config_text(lines: List(String)) -> String {
  string.join(lines, "\n") <> "\n"
}

fn contract_self_check() -> Nil {
  let encoded = cane_process.to_dynamic(settings.encode(settings.defaults()))
  let typed_decode = case settings.decode(encoded) {
    Ok(merged) ->
      case settings.get(merged, "log_level") {
        Ok("info") -> True
        _ -> False
      }
    Error(_) -> False
  }
  let wrong_type_rejected = case
    settings.decode(cane_process.to_dynamic("not-a-map"))
  {
    Error(_) -> True
    Ok(_) -> False
  }
  let custom_feedback_rejected = case
    eff.decode_outcome(settings.decode, eff.Custom(encoded))
  {
    Error(_) -> True
    Ok(_) -> False
  }
  io.println(
    "[check] typed-decode="
    <> bool_text(typed_decode)
    <> " wrong-type-rejected="
    <> bool_text(wrong_type_rejected)
    <> " custom-feedback-rejected="
    <> bool_text(custom_feedback_rejected),
  )
}

fn bootstrap_tenant_a(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
) -> Tenant {
  let config_id = runtime.insert(rt, config.schema("tenant-a", channels))
  print_trace(subjects.config, 4)
  print_effective(rt, config_id, "tenant-a")
  let logger_id = runtime.insert(rt, logger.schema("tenant-a", channels))
  print_trace(subjects.logger, 2)
  let service_id = runtime.insert(rt, service.schema("tenant-a", channels))
  print_trace(subjects.logger, 2)
  print_trace(subjects.service, 3)
  print_trace(subjects.child, 2)
  io.println(
    "[bootstrap] tenant=tenant-a config="
    <> id.format(config_id)
    <> " logger="
    <> id.format(logger_id)
    <> " service="
    <> id.format(service_id),
  )
  Tenant(
    tenant: "tenant-a",
    config_id: config_id,
    logger_id: logger_id,
    service_id: service_id,
  )
}

fn bootstrap_tenant_b(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
  tenant_a: Tenant,
) -> Tenant {
  let config_id = runtime.insert(rt, config.schema("tenant-b", channels))
  print_trace(subjects.config, 4)
  print_effective(rt, config_id, "tenant-b")
  let logger_id = runtime.insert(rt, logger.schema("tenant-b", channels))
  print_trace(subjects.logger, 2)
  let service_id = runtime.insert(rt, service.schema("tenant-b", channels))
  print_trace(subjects.logger, 2)
  print_trace(subjects.service, 3)
  print_trace(subjects.child, 2)
  io.println(
    "[bootstrap] tenant=tenant-b config="
    <> id.format(config_id)
    <> " logger="
    <> id.format(logger_id)
    <> " service="
    <> id.format(service_id),
  )
  let tenant_b =
    Tenant(
      tenant: "tenant-b",
      config_id: config_id,
      logger_id: logger_id,
      service_id: service_id,
    )
  print_isolation(rt, tenant_a, tenant_b)
  tenant_b
}

fn print_isolation(
  rt: runtime.Runtime,
  tenant_a: Tenant,
  tenant_b: Tenant,
) -> Nil {
  let settings_a =
    runtime.expect_lookup(rt, tenant_a.config_id, "settings", settings.decode)
  let settings_b =
    runtime.expect_lookup(rt, tenant_b.config_id, "settings", settings.decode)
  let level_a =
    ensure_ok(settings.get(settings_a, "log_level"), "read tenant-a log_level")
  let level_b =
    ensure_ok(settings.get(settings_b, "log_level"), "read tenant-b log_level")
  io.println(
    "[isolation] key=settings tenant-a=log_level="
    <> level_a
    <> " tenant-b=log_level="
    <> level_b,
  )
  let #(file_a, _) =
    runtime.expect_lookup(rt, tenant_a.logger_id, "log", logger.decode_sink)
  let #(file_b, _) =
    runtime.expect_lookup(rt, tenant_b.logger_id, "log", logger.decode_sink)
  io.println(
    "[isolation] key=log tenant-a-file="
    <> file_a
    <> " tenant-b-file="
    <> file_b,
  )
}

fn runtime_peer_logs(rt: runtime.Runtime, tenant_a: Tenant) -> Nil {
  let #(path, _) =
    runtime.expect_lookup(rt, tenant_a.logger_id, "log", logger.decode_sink)
  let content = ensure_ok(workspace.read_file(path), "read tenant-a log file")
  print_log_content("tenant-a", path, content)
}

fn print_log_content(tenant: String, path: String, content: String) -> Nil {
  content
  |> string.split("\n")
  |> list.filter(fn(line) { line != "" })
  |> list.each(fn(line) {
    io.println(
      "[logfile] tenant=" <> tenant <> " file=" <> path <> " raw=" <> line,
    )
  })
}

fn optional_dependency_late(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
  tenant_a: Tenant,
) -> Tenant {
  let metrics_id =
    runtime.insert(rt, metrics.schema("tenant-a", metrics.Healthy, channels))
  print_trace(subjects.metrics, 1)
  print_trace(subjects.service, 1)
  let count =
    runtime.expect_lookup(rt, tenant_a.service_id, "metrics", decode_int)
  io.println(
    "[optional] metrics added tenant=tenant-a healthy=true record-count="
    <> int.to_string(count)
    <> " service-active=true",
  )
  runtime.retire(rt, metrics_id)
  print_trace(subjects.service, 1)
  print_trace(subjects.metrics, 1)
  let absent = runtime.expect_absent(rt, tenant_a.service_id, "metrics")
  io.println(
    "[optional] metrics retired tenant=tenant-a key=metrics binding-absent="
    <> bool_text(absent)
    <> " service-active=true reloaded=false",
  )
  tenant_a
}

fn optional_dependency_failure(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
  tenant_a: Tenant,
) -> Tenant {
  let metrics_id =
    runtime.insert(
      rt,
      metrics.schema(
        "tenant-a",
        metrics.Failing("metrics backend unavailable"),
        channels,
      ),
    )
  print_trace(subjects.metrics, 1)
  print_trace(subjects.service, 1)
  let #(tenant_label, _) =
    runtime.expect_lookup(
      rt,
      tenant_a.service_id,
      "service",
      service.decode_service_binding,
    )
  io.println(
    "[optional] metrics failure tenant="
    <> tenant_label
    <> " degraded=true service-active=true",
  )
  runtime.retire(rt, metrics_id)
  print_trace(subjects.service, 1)
  print_trace(subjects.metrics, 1)
  let absent = runtime.expect_absent(rt, tenant_a.service_id, "metrics")
  io.println(
    "[optional] failing metrics retired tenant=tenant-a key=metrics binding-absent="
    <> bool_text(absent)
    <> " service-active=true",
  )
  tenant_a
}

fn hot_config_update(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
  tenant_a: Tenant,
) -> Tenant {
  let old_settings =
    runtime.expect_lookup(rt, tenant_a.config_id, "settings", settings.decode)
  let old_dir =
    ensure_ok(settings.get(old_settings, "log_dir"), "read old log_dir")
  let old_file_name =
    ensure_ok(settings.get(old_settings, "log_file"), "read old log_file")
  let old_file_path = workspace.log_file_path(old_dir, old_file_name)
  ensure_ok(
    workspace.write_layer(
      "tenant-a",
      settings.Project,
      config_text([
        "log_dir = build/workspace/tenant-a/logs-v2",
        "log_file = tenant-a-v2.log",
        "log_level = trace",
        "retention_days = 1",
      ]),
    ),
    "write tenant-a hot project override",
  )
  io.println(
    "[hot-update] override tenant=tenant-a layer=project path="
    <> workspace.layer_path("tenant-a", settings.Project)
    <> " keys=4",
  )
  let new_config_id =
    runtime.replace(rt, tenant_a.config_id, config.schema("tenant-a", channels))
  print_trace(subjects.child, 1)
  print_trace(subjects.service, 1)
  print_trace(subjects.logger, 3)
  print_trace(subjects.config, 2)
  print_trace(subjects.config, 4)
  print_trace(subjects.logger, 2)
  print_trace(subjects.logger, 1)
  print_trace(subjects.service, 2)
  print_trace(subjects.logger, 1)
  print_trace(subjects.service, 1)
  print_trace(subjects.child, 2)
  print_effective(rt, new_config_id, "tenant-a")
  let new_settings =
    runtime.expect_lookup(rt, new_config_id, "settings", settings.decode)
  let new_dir =
    ensure_ok(settings.get(new_settings, "log_dir"), "read new log_dir")
  let new_file_name =
    ensure_ok(settings.get(new_settings, "log_file"), "read new log_file")
  let new_file_path = workspace.log_file_path(new_dir, new_file_name)
  let new_content =
    ensure_ok(workspace.read_file(new_file_path), "read new tenant-a log")
  print_log_content("tenant-a", new_file_path, new_content)
  let old_dir_present =
    ensure_ok(workspace.is_dir(old_dir), "check old log_dir")
  let old_file_present =
    ensure_ok(workspace.exists(old_file_path), "check old log file")
  let new_dir_present =
    ensure_ok(workspace.is_dir(new_dir), "check new log_dir")
  let new_file_present =
    ensure_ok(workspace.exists(new_file_path), "check new log file")
  io.println(
    "[hot-update] old-dir-present="
    <> bool_text(old_dir_present)
    <> " old-file-present="
    <> bool_text(old_file_present)
    <> " new-dir-present="
    <> bool_text(new_dir_present)
    <> " new-file-present="
    <> bool_text(new_file_present)
    <> " reloaded=true",
  )
  Tenant(
    tenant: tenant_a.tenant,
    config_id: new_config_id,
    logger_id: tenant_a.logger_id,
    service_id: tenant_a.service_id,
  )
}

fn broken_config_layer(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
) -> Nil {
  let bad_id =
    runtime.insert_expecting_failure(rt, config.schema("tenant-bad", channels))
  print_trace(subjects.config, 3)
  let snapshot_present =
    ensure_ok(
      workspace.exists(workspace.snapshot_path("tenant-bad")),
      "check tenant-bad snapshot",
    )
  runtime.retire(rt, bad_id)
  io.println(
    "[config-failure] tenant=tenant-bad rejected=true snapshot-present="
    <> bool_text(snapshot_present),
  )
}

fn init_failure_rollback(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  channels: trace.Channels,
) -> Nil {
  let config_id = runtime.insert(rt, config.schema("tenant-fail", channels))
  print_trace(subjects.config, 4)
  let snapshot_present =
    ensure_ok(
      workspace.exists(workspace.snapshot_path("tenant-fail")),
      "check tenant-fail snapshot",
    )
  let logger_id =
    runtime.insert_expecting_failure(rt, logger.schema("tenant-fail", channels))
  print_trace(subjects.logger, 2)
  let log_absent = runtime.expect_absent(rt, config_id, "log")
  runtime.retire(rt, logger_id)
  io.println(
    "[rollback] logger-init-failed tenant=tenant-fail snapshot-present="
    <> bool_text(snapshot_present)
    <> " log-key-absent="
    <> bool_text(log_absent),
  )
  runtime.retire(rt, config_id)
  print_trace(subjects.config, 2)
  let snapshot_after =
    ensure_ok(
      workspace.exists(workspace.snapshot_path("tenant-fail")),
      "check tenant-fail snapshot after rollback",
    )
  let tenant_dir_present =
    ensure_ok(
      workspace.is_dir(workspace.tenant_dir("tenant-fail")),
      "check tenant-fail directory after rollback",
    )
  let fixture_path = workspace.root <> "/logs-occupied"
  let fixture_intact =
    ensure_ok(workspace.is_file(fixture_path), "check tenant-fail fixture")
  let log_dir_present =
    ensure_ok(workspace.is_dir(fixture_path), "check tenant-fail log dir")
  let log_file_present =
    ensure_ok(
      workspace.exists(fixture_path <> "/service.log"),
      "check tenant-fail log file",
    )
  io.println(
    "[rollback] cleanup tenant=tenant-fail snapshot-present="
    <> bool_text(snapshot_after)
    <> " tenant-dir-present="
    <> bool_text(tenant_dir_present)
    <> " fixture-file-intact="
    <> bool_text(fixture_intact)
    <> " log-dir-present="
    <> bool_text(log_dir_present)
    <> " log-file-present="
    <> bool_text(log_file_present),
  )
}

fn dynamic_child_component(
  rt: runtime.Runtime,
  tenant_a: Tenant,
  tenant_b: Tenant,
) -> Nil {
  let #(label_a, child_a) =
    runtime.expect_lookup(
      rt,
      tenant_a.service_id,
      "service",
      service.decode_service_binding,
    )
  let #(label_b, child_b) =
    runtime.expect_lookup(
      rt,
      tenant_b.service_id,
      "service",
      service.decode_service_binding,
    )
  io.println(
    "[dynamic-child] tenant="
    <> label_a
    <> " child="
    <> child_a
    <> " instantiated=true",
  )
  io.println(
    "[dynamic-child] tenant="
    <> label_b
    <> " child="
    <> child_b
    <> " instantiated=true",
  )
}

fn shutdown(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  tenant_a: Tenant,
  tenant_b: Tenant,
) -> Nil {
  retire_tenant(rt, subjects, tenant_a)
  retire_tenant(rt, subjects, tenant_b)
  let absent = artifacts_absent()
  io.println("[shutdown] retired=true artifacts-absent=" <> bool_text(absent))
}

fn retire_tenant(
  rt: runtime.Runtime,
  subjects: trace.Subjects,
  tenant: Tenant,
) -> Nil {
  runtime.retire(rt, tenant.service_id)
  print_trace(subjects.child, 1)
  print_trace(subjects.service, 1)
  runtime.retire(rt, tenant.logger_id)
  print_trace(subjects.logger, 3)
  runtime.retire(rt, tenant.config_id)
  print_trace(subjects.config, 2)
}

fn artifacts_absent() -> Bool {
  let snapshots_absent =
    list.all(["tenant-a", "tenant-b", "tenant-fail"], fn(tenant) {
      !ensure_ok(
        workspace.exists(workspace.snapshot_path(tenant)),
        "check snapshot absence",
      )
    })
  let log_dirs_absent =
    list.all(
      [
        "build/workspace/tenant-a/logs",
        "build/workspace/tenant-a/logs-v2",
        "build/workspace/tenant-b/logs",
      ],
      fn(path) { !ensure_ok(workspace.is_dir(path), "check log dir absence") },
    )
  let tenant_dirs_absent =
    list.all(["tenant-a", "tenant-b"], fn(tenant) {
      !ensure_ok(
        workspace.is_dir(workspace.tenant_dir(tenant)),
        "check tenant dir absence",
      )
    })
  let fixture_intact =
    ensure_ok(
      workspace.is_file(workspace.root <> "/logs-occupied"),
      "check fixture intact",
    )
  snapshots_absent && log_dirs_absent && tenant_dirs_absent && fixture_intact
}

fn print_effective(
  rt: runtime.Runtime,
  config_id: ComponentId,
  tenant: String,
) -> Nil {
  let merged = runtime.expect_lookup(rt, config_id, "settings", settings.decode)
  settings.entries(merged)
  |> list.each(fn(entry) {
    let #(key, value, source) = entry
    io.println(
      "[config-effective] tenant="
      <> tenant
      <> " key="
      <> key
      <> " value="
      <> value
      <> " source="
      <> source,
    )
  })
}

fn print_trace(subject: process.Subject(trace.Message), count: Int) -> Nil {
  runtime.expect_many(subject, count)
  |> list.each(fn(message) { io.println(trace.render(message)) })
}

fn decode_int(value: Value) -> Result(Int, String) {
  decode.run(value, decode.int)
  |> result.map_error(fn(_) { "expected int value" })
}

fn ensure_ok(result: Result(a, String), context: String) -> a {
  case result {
    Ok(value) -> value
    Error(reason) -> {
      io.println("[error] context=" <> context <> " reason=" <> reason)
      panic as { context <> ": " <> reason }
    }
  }
}

fn bool_text(flag: Bool) -> String {
  case flag {
    True -> "true"
    False -> "false"
  }
}
