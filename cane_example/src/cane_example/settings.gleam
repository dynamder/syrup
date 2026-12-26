//// Pure settings logic: layered parsing, merging, source tracking, snapshot
//// rendering, and binding encoding. No IO lives in this module.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Layer {
  Default
  System
  User
  Project
}

pub type Setting {
  Setting(value: String, source: Layer)
}

pub type Settings {
  Settings(entries: Dict(String, Setting))
}

pub fn layer_label(layer: Layer) -> String {
  case layer {
    Default -> "default"
    System -> "system"
    User -> "user"
    Project -> "project"
  }
}

pub fn layer_from_label(label: String) -> Result(Layer, String) {
  case label {
    "default" -> Ok(Default)
    "system" -> Ok(System)
    "user" -> Ok(User)
    "project" -> Ok(Project)
    _ -> Error("unknown config layer: " <> label)
  }
}

pub fn defaults() -> Settings {
  Settings(
    entries: dict.from_list([
      #("log_dir", Setting(value: "build/workspace/logs", source: Default)),
      #("log_file", Setting(value: "service.log", source: Default)),
      #("log_level", Setting(value: "info", source: Default)),
      #("retention_days", Setting(value: "14", source: Default)),
      #("service_name", Setting(value: "service", source: Default)),
    ]),
  )
}

pub fn parse_layer(
  content: String,
  path: String,
) -> Result(Dict(String, String), String) {
  content
  |> string.split("\n")
  |> parse_lines(path, 1, dict.new())
}

fn parse_lines(
  lines: List(String),
  path: String,
  line_number: Int,
  acc: Dict(String, String),
) -> Result(Dict(String, String), String) {
  case lines {
    [] -> Ok(acc)
    [raw_line, ..rest] -> {
      let line = string.trim(raw_line)
      case line {
        "" -> parse_lines(rest, path, line_number + 1, acc)
        _ ->
          case string.starts_with(line, "#") {
            True -> parse_lines(rest, path, line_number + 1, acc)
            False ->
              case string.split_once(line, "=") {
                Error(_) ->
                  Error(line_error(path, line_number, "expected 'key = value'"))
                Ok(#(raw_key, raw_value)) -> {
                  let key = string.trim(raw_key)
                  let value = string.trim(raw_value)
                  case key, value {
                    "", _ -> Error(line_error(path, line_number, "empty key"))
                    _, "" -> Error(line_error(path, line_number, "empty value"))
                    _, _ ->
                      parse_lines(
                        rest,
                        path,
                        line_number + 1,
                        dict.insert(acc, key, value),
                      )
                  }
                }
              }
          }
      }
    }
  }
}

fn line_error(path: String, line_number: Int, message: String) -> String {
  path <> ":" <> int.to_string(line_number) <> ": " <> message
}

pub fn merge_layer(
  settings: Settings,
  layer: Layer,
  entries: Dict(String, String),
) -> Settings {
  let updated =
    dict.fold(entries, settings.entries, fn(acc, key, value) {
      dict.insert(acc, key, Setting(value: value, source: layer))
    })
  Settings(entries: updated)
}

pub fn get(settings: Settings, key: String) -> Result(String, String) {
  case dict.get(settings.entries, key) {
    Ok(setting) -> Ok(setting.value)
    Error(_) -> Error("setting not found: " <> key)
  }
}

pub fn describe(settings: Settings, key: String) -> Result(String, String) {
  case dict.get(settings.entries, key) {
    Ok(setting) -> Ok(layer_label(setting.source))
    Error(_) -> Error("setting not found: " <> key)
  }
}

pub fn entries(settings: Settings) -> List(#(String, String, String)) {
  settings.entries
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.map(fn(pair) {
    let #(key, setting) = pair
    #(key, setting.value, layer_label(setting.source))
  })
}

pub fn snapshot(settings: Settings) -> String {
  let body =
    settings
    |> entries
    |> list.map(fn(entry) {
      let #(key, value, _) = entry
      key <> " = " <> value
    })
    |> string.join("\n")
  case body {
    "" -> ""
    _ -> body <> "\n"
  }
}

pub fn encode(settings: Settings) -> Dict(String, String) {
  settings
  |> entries
  |> list.map(fn(entry) {
    let #(key, value, source) = entry
    #(key, source <> ":" <> value)
  })
  |> dict.from_list
}

pub fn decode(value: Dynamic) -> Result(Settings, String) {
  case decode.run(value, decode.dict(decode.string, decode.string)) {
    Error(_) -> Error("invalid settings binding")
    Ok(encoded) -> {
      use parsed <- result.try(
        encoded
        |> dict.to_list
        |> list.try_map(fn(pair) {
          let #(key, raw) = pair
          case string.split_once(raw, ":") {
            Error(_) -> Error("invalid setting encoding: " <> key)
            Ok(#(source_label, raw_value)) ->
              case layer_from_label(source_label) {
                Error(reason) -> Error(reason)
                Ok(layer) ->
                  Ok(#(key, Setting(value: raw_value, source: layer)))
              }
          }
        }),
      )
      Ok(Settings(entries: dict.from_list(parsed)))
    }
  }
}
