import cane/component.{type Component, Component as ComponentCtor}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/service_key.{type ServiceKey}
import cane/service_value
import cane/table.{type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import cane/update.{type Update}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Edit {
  Put(key: String, value: String)
  Drop(key: String)
  NoChange
}

pub type Script {
  Script(edits: List(Edit), raise_at: Option(Int), reason: String)
}

pub type ComponentSpec {
  ComponentSpec(
    name: String,
    deps: List(String),
    provides: List(String),
    script: Script,
  )
}

pub type Schedule {
  KernelOrder
  ReverseOrder
  ReversePhases
}

pub type BuildError {
  InvalidComponentName(String)
  InvalidDependencyKey(String)
  InvalidProvidedKey(String)
  InvalidEditKey(String)
  UndeclaredUpdateKey(String)
}

fn parse_name(raw: String) -> Result(InstanceName, BuildError) {
  case instance_name.new(raw) {
    Ok(name) -> Ok(name)
    Error(_) -> Error(InvalidComponentName(raw))
  }
}

fn parse_keys(
  raws: List(String),
  on_error: fn(String) -> BuildError,
) -> Result(List(ServiceKey), BuildError) {
  case raws {
    [] -> Ok([])
    [raw, ..rest] ->
      case service_key.new(raw) {
        Error(_) -> Error(on_error(raw))
        Ok(key) ->
          case parse_keys(rest, on_error) {
            Error(error) -> Error(error)
            Ok(keys) -> Ok([key, ..keys])
          }
      }
  }
}

fn parse_edit_key(raw: String) -> Result(ServiceKey, BuildError) {
  case service_key.new(raw) {
    Ok(key) -> Ok(key)
    Error(_) -> Error(InvalidEditKey(raw))
  }
}

fn parse_update(
  provides: List(ServiceKey),
  table: Table,
) -> Result(Update, BuildError) {
  case update.new(provides, table) {
    Ok(parsed) -> Ok(parsed)
    Error(update.UndeclaredKey(key)) ->
      Error(UndeclaredUpdateKey(service_key.to_string(key)))
  }
}

fn dedup_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  case keys {
    [] -> []
    [first, ..rest] -> [
      first,
      ..dedup_keys(list.filter(rest, fn(key) { key != first }))
    ]
  }
}

pub fn script_steps(
  script: Script,
  provides: List(ServiceKey),
) -> Result(List(#(Update, Undo)), BuildError) {
  let Script(edits, raise_at, _reason) = script
  let reachable = case raise_at {
    Some(index) -> list.take(edits, index)
    None -> edits
  }
  fold_edits(reachable, provides, dict.new(), [])
}

fn apply_edit(
  edit: Edit,
  provides: List(ServiceKey),
  current: Table,
) -> Result(#(Update, Undo, Table), BuildError) {
  case edit {
    Put(raw_key, raw_value) -> {
      use key <- result.try(parse_edit_key(raw_key))
      let value = service_value.new(raw_value)
      let undo = case dict.get(current, key) {
        Ok(previous) -> Restore(key, previous)
        Error(Nil) -> Withdraw(key)
      }
      let next = dict.insert(current, key, value)
      use accepted <- result.try(parse_update(provides, next))
      Ok(#(accepted, undo, next))
    }
    Drop(raw_key) -> {
      use key <- result.try(parse_edit_key(raw_key))
      case dict.get(current, key) {
        Ok(previous) -> {
          let next = dict.delete(current, key)
          use accepted <- result.try(parse_update(provides, next))
          Ok(#(accepted, Restore(key, previous), next))
        }
        Error(Nil) -> {
          use accepted <- result.try(parse_update(provides, current))
          Ok(#(accepted, Custom("noop"), current))
        }
      }
    }
    NoChange -> {
      use accepted <- result.try(parse_update(provides, current))
      Ok(#(accepted, Custom("noop"), current))
    }
  }
}

fn fold_edits(
  edits: List(Edit),
  provides: List(ServiceKey),
  current: Table,
  acc: List(#(Update, Undo)),
) -> Result(List(#(Update, Undo)), BuildError) {
  case edits {
    [] -> Ok(list.reverse(acc))
    [edit, ..rest] ->
      case apply_edit(edit, provides, current) {
        Error(error) -> Error(error)
        Ok(#(accepted, undo, next_table)) ->
          fold_edits(rest, provides, next_table, [#(accepted, undo), ..acc])
      }
  }
}

type Cursor {
  Cursor(
    steps: List(#(Update, Undo)),
    index: Int,
    raise_at: Option(Int),
    reason: String,
  )
}

fn cursor_iterator(cursor: Cursor) -> Iterator {
  iterator.from_fn(fn(_ctx) {
    let at_raise = case cursor.raise_at {
      Some(index) -> index == cursor.index
      None -> False
    }
    case at_raise {
      True -> Some(Raise(cursor.reason))
      False ->
        case cursor.steps {
          [] -> None
          [#(recorded_update, undo), ..rest] ->
            Some(Yield(
              recorded_update,
              undo,
              cursor_at(rest, cursor.index + 1, cursor.raise_at, cursor.reason),
            ))
        }
    }
  })
}

fn cursor_at(
  steps: List(#(Update, Undo)),
  index: Int,
  raise_at: Option(Int),
  reason: String,
) -> Iterator {
  case steps {
    [] ->
      case raise_at {
        Some(at) ->
          case at == index {
            True ->
              cursor_iterator(Cursor(
                steps: [],
                index: index,
                raise_at: raise_at,
                reason: reason,
              ))
            False -> iterator.done()
          }
        None -> iterator.done()
      }
    _ ->
      cursor_iterator(Cursor(
        steps: steps,
        index: index,
        raise_at: raise_at,
        reason: reason,
      ))
  }
}

pub fn iterator_from_script(
  script: Script,
  provides: List(ServiceKey),
) -> Result(Iterator, BuildError) {
  case script_steps(script, provides) {
    Error(error) -> Error(error)
    Ok(steps) -> {
      let Script(_, raise_at, reason) = script
      Ok(cursor_at(steps, 0, raise_at, reason))
    }
  }
}

pub fn component_of(
  spec: ComponentSpec,
) -> Result(#(InstanceName, Component), BuildError) {
  let ComponentSpec(name, raw_deps, raw_provides, script) = spec
  use parsed_name <- result.try(parse_name(name))
  use deps <- result.try(parse_keys(raw_deps, InvalidDependencyKey))
  use provides <- result.try(parse_keys(raw_provides, InvalidProvidedKey))
  let unique_deps = dedup_keys(deps)
  let unique_provides = dedup_keys(provides)
  use effect <- result.try(iterator_from_script(script, unique_provides))
  Ok(#(
    parsed_name,
    ComponentCtor(deps: unique_deps, provides: unique_provides, effect: effect),
  ))
}
