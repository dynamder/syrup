import cane/runtime/process as cane_process
import cane_example/settings
import gleam/dict
import gleeunit/should

pub fn parse_layer_reads_pairs_and_skips_comments_and_blanks_test() -> Nil {
  let content = "# settings\n\n log_level = debug \r\nlog_file=tenant-a.log\n"
  let expected =
    dict.from_list([#("log_level", "debug"), #("log_file", "tenant-a.log")])
  settings.parse_layer(content, "build/workspace/etc/tenant-a.conf")
  |> should.equal(Ok(expected))
  Nil
}

pub fn parse_layer_reports_path_and_line_for_missing_separator_test() -> Nil {
  let content = "# settings\nlog_level = debug\nmissing-separator\n"
  settings.parse_layer(content, "build/workspace/project/bad.conf")
  |> should.equal(Error(
    "build/workspace/project/bad.conf:3: expected 'key = value'",
  ))
  Nil
}

pub fn parse_layer_reports_empty_key_and_value_with_line_numbers_test() -> Nil {
  settings.parse_layer(
    "log_level = debug\n = value\n",
    "build/workspace/x.conf",
  )
  |> should.equal(Error("build/workspace/x.conf:2: empty key"))
  settings.parse_layer("log_level = debug\nkey = \n", "build/workspace/x.conf")
  |> should.equal(Error("build/workspace/x.conf:2: empty value"))
  Nil
}

pub fn parse_layer_last_duplicate_wins_test() -> Nil {
  let content = "log_level = info\nlog_level = debug\n"
  settings.parse_layer(content, "build/workspace/x.conf")
  |> should.equal(Ok(dict.from_list([#("log_level", "debug")])))
  Nil
}

pub fn merge_layer_applies_overrides_and_tracks_sources_test() -> Nil {
  let system =
    dict.from_list([
      #("log_level", "warn"),
      #("retention_days", "30"),
    ])
  let user =
    dict.from_list([#("log_level", "error"), #("log_file", "tenant-a.log")])
  let project =
    dict.from_list([#("log_level", "debug"), #("log_dir", "custom/logs")])
  let merged =
    settings.defaults()
    |> settings.merge_layer(settings.System, system)
    |> settings.merge_layer(settings.User, user)
    |> settings.merge_layer(settings.Project, project)
  settings.get(merged, "log_level") |> should.equal(Ok("debug"))
  settings.describe(merged, "log_level") |> should.equal(Ok("project"))
  settings.get(merged, "log_file") |> should.equal(Ok("tenant-a.log"))
  settings.describe(merged, "log_file") |> should.equal(Ok("user"))
  settings.describe(merged, "retention_days") |> should.equal(Ok("system"))
  settings.describe(merged, "service_name") |> should.equal(Ok("default"))
  settings.get(merged, "missing")
  |> should.equal(Error("setting not found: missing"))
  Nil
}

pub fn snapshot_is_sorted_and_terminated_test() -> Nil {
  settings.snapshot(settings.defaults())
  |> should.equal(
    "log_dir = build/workspace/logs\nlog_file = service.log\nlog_level = info\nretention_days = 14\nservice_name = service\n",
  )
  Nil
}

pub fn encode_decode_roundtrip_test() -> Nil {
  let original = settings.defaults()
  let encoded = settings.encode(original)
  let dynamic = cane_process.to_dynamic(encoded)
  let decoded = settings.decode(dynamic)
  case decoded {
    Ok(roundtrip) ->
      settings.entries(roundtrip) |> should.equal(settings.entries(original))
    Error(reason) -> panic as { "decode failed: " <> reason }
  }
  Nil
}

pub fn decode_rejects_invalid_shapes_and_sources_test() -> Nil {
  case settings.decode(cane_process.to_dynamic("not-a-map")) {
    Error(_) -> Nil
    Ok(_) -> panic as { "wrong type should be rejected" }
  }
  let bad = dict.from_list([#("log_level", "bogus:debug")])
  case settings.decode(cane_process.to_dynamic(bad)) {
    Error(reason) -> reason |> should.equal("unknown config layer: bogus")
    Ok(_) -> panic as { "unknown source should be rejected" }
  }
  Nil
}
