//// Workspace layout and the only filesystem adapter in the example. Every
//// simplifile call is wrapped so errors become readable strings.

import cane_example/settings
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import simplifile

pub type TreeEntry {
  TreeEntry(kind: String, path: String)
}

pub const root = "build/workspace"

pub fn layer_path(tenant: String, layer: settings.Layer) -> String {
  case layer {
    settings.Default -> root <> "/defaults/" <> tenant <> ".conf"
    settings.System -> root <> "/etc/" <> tenant <> ".conf"
    settings.User -> root <> "/home/" <> tenant <> ".conf"
    settings.Project -> root <> "/project/" <> tenant <> ".conf"
  }
}

pub fn tenant_dir(tenant: String) -> String {
  root <> "/" <> tenant
}

pub fn snapshot_path(tenant: String) -> String {
  tenant_dir(tenant) <> "/effective.conf"
}

pub fn log_file_path(log_dir: String, log_file: String) -> String {
  log_dir <> "/" <> log_file
}

pub fn reset() -> Result(Nil, String) {
  case simplifile.exists(root, follow_links: True) {
    Error(error) -> Error(describe(root, error))
    Ok(False) -> ensure_dir(root)
    Ok(True) ->
      case simplifile.delete(root) {
        Error(error) -> Error(describe(root, error))
        Ok(Nil) -> ensure_dir(root)
      }
  }
}

pub fn ensure_dir(path: String) -> Result(Nil, String) {
  case simplifile.create_directory_all(path) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn read_optional(path: String) -> Result(Option(String), String) {
  case simplifile.read(path) {
    Ok(content) -> Ok(Some(content))
    Error(simplifile.Enoent) -> Ok(None)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn read_file(path: String) -> Result(String, String) {
  case simplifile.read(path) {
    Ok(content) -> Ok(content)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn write_file(path: String, content: String) -> Result(Nil, String) {
  case parent_dir(path) {
    "" -> write_raw(path, content)
    directory ->
      case ensure_dir(directory) {
        Error(reason) -> Error(reason)
        Ok(Nil) -> write_raw(path, content)
      }
  }
}

fn write_raw(path: String, content: String) -> Result(Nil, String) {
  case simplifile.write(to: path, contents: content) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn write_layer(
  tenant: String,
  layer: settings.Layer,
  content: String,
) -> Result(Nil, String) {
  write_file(layer_path(tenant, layer), content)
}

pub fn append_file(path: String, content: String) -> Result(Nil, String) {
  case simplifile.append(to: path, contents: content) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn remove_file(path: String) -> Result(Nil, String) {
  case simplifile.delete_file(path) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn remove_dir(path: String) -> Result(Nil, String) {
  case simplifile.delete(path) {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn exists(path: String) -> Result(Bool, String) {
  case simplifile.exists(path, follow_links: True) {
    Ok(flag) -> Ok(flag)
    Error(simplifile.Enotdir) -> Ok(False)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn is_file(path: String) -> Result(Bool, String) {
  case simplifile.is_file(path) {
    Ok(flag) -> Ok(flag)
    Error(simplifile.Enotdir) -> Ok(False)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn is_dir(path: String) -> Result(Bool, String) {
  case simplifile.is_directory(path) {
    Ok(flag) -> Ok(flag)
    Error(simplifile.Enotdir) -> Ok(False)
    Error(error) -> Error(describe(path, error))
  }
}

pub fn tree() -> Result(List(TreeEntry), String) {
  case walk(root) {
    Error(reason) -> Error(reason)
    Ok(entries) -> {
      let all = [TreeEntry(kind: "dir", path: root), ..entries]
      Ok(
        list.sort(all, fn(left, right) { string.compare(left.path, right.path) }),
      )
    }
  }
}

fn walk(directory: String) -> Result(List(TreeEntry), String) {
  case simplifile.read_directory(at: directory) {
    Error(error) -> Error(describe(directory, error))
    Ok(names) -> walk_entries(list.sort(names, string.compare), directory, [])
  }
}

fn walk_entries(
  names: List(String),
  directory: String,
  acc: List(TreeEntry),
) -> Result(List(TreeEntry), String) {
  case names {
    [] -> Ok(acc)
    [name, ..rest] -> {
      let path = directory <> "/" <> name
      case simplifile.is_directory(path) {
        Error(error) -> Error(describe(path, error))
        Ok(True) ->
          case walk(path) {
            Error(reason) -> Error(reason)
            Ok(nested) ->
              walk_entries(
                rest,
                directory,
                list.append(acc, [TreeEntry(kind: "dir", path: path), ..nested]),
              )
          }
        Ok(False) ->
          walk_entries(
            rest,
            directory,
            list.append(acc, [TreeEntry(kind: "file", path: path)]),
          )
      }
    }
  }
}

fn parent_dir(path: String) -> String {
  path
  |> string.split("/")
  |> list.reverse
  |> list.drop(1)
  |> list.reverse
  |> string.join("/")
}

fn describe(path: String, error: simplifile.FileError) -> String {
  path <> ": " <> simplifile.describe_error(error)
}
