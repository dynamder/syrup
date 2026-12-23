import cane/component.{type Component, Component as ComponentCtor}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/service_key.{type ServiceKey}
import cane/service_value
import cane/table.{type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import cane/update.{type Update}
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck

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

pub type Ref {
  Named(name: String)
  Anon(slot: Int)
}

pub type Orchestration {
  InsertSpec(spec: String)
  InsertAnon(spec: String)
  RetireSpec(ref: Ref)
  RemoveSpec(ref: Ref)
}

pub type Scenario {
  Scenario(
    components: List(ComponentSpec),
    orchestration: List(Orchestration),
    max_script_len: Int,
  )
}

pub type IllegalEvent {
  IllegalDuplicateInsert(spec: String)
  IllegalProviderConflict(spec: String)
  IllegalUnknownRetire(name: String)
  IllegalUnknownRemove(name: String)
}

pub type IllegalCase {
  IllegalUndeclaredUpdate(value: String)
  IllegalDuplicateName
  IllegalProviderConflictCase(retired: Bool)
  IllegalRemoveNotRetired
  IllegalRemoveNotInactive
  IllegalRemoveNonEmptyBindings
  IllegalRemoveWithChild
  IllegalRetireAgain
  IllegalUnknownRetireCase
  IllegalUnknownRemoveCase
  IllegalNonReloadingAdvance
  IllegalNonReloadingFinish
  IllegalNonReloadingDivert
  IllegalNonReloadingDivertWithoutStep
  IllegalInvalidKey(index: Int)
  IllegalInvalidName(index: Int)
}

pub type Sentinel {
  SentinelRaise(reason: String)
  SentinelYield(key: String, value: String)
}

type RawOp {
  RawOp(kind: Int, arg: Int)
}

type LiveRef {
  LiveRef(ref: Ref, spec: String, retired: Bool)
}

fn pool_name(index: Int) -> String {
  "p" <> int.to_string(index)
}

fn pool_key(index: Int) -> String {
  "ns/k" <> int.to_string(index)
}

fn max_int(a: Int, b: Int) -> Int {
  case a >= b {
    True -> a
    False -> b
  }
}

fn value_gen() -> qcheck.Generator(String) {
  qcheck.map(qcheck.bounded_int(0, 2), fn(index) { "v" <> int.to_string(index) })
}

fn spec_name_gen() -> qcheck.Generator(String) {
  qcheck.map(qcheck.bounded_int(0, 2), pool_name)
}

fn component_keys(index: Int) -> List(String) {
  [pool_key(index), pool_key(index + 3)]
}

fn single_key_edit_gen(key: String) -> qcheck.Generator(Edit) {
  qcheck.from_generators(
    qcheck.map(value_gen(), fn(value) { Put(key, value) }),
    [qcheck.return(Drop(key)), qcheck.return(NoChange)],
  )
}

fn edit_gen(keys: List(String)) -> qcheck.Generator(Edit) {
  case keys {
    [] -> qcheck.return(NoChange)
    [first, ..rest] ->
      qcheck.from_generators(
        single_key_edit_gen(first),
        list.map(rest, single_key_edit_gen),
      )
  }
}

fn edit_list_gen(
  keys: List(String),
  max_length: Int,
) -> qcheck.Generator(List(Edit)) {
  qcheck.generic_list(edit_gen(keys), qcheck.bounded_int(0, max_length))
}

fn totalized(edits: List(Edit), keys: List(String), total: Bool) -> List(Edit) {
  case total {
    True -> list.append(edits, list.map(keys, fn(key) { Put(key, "tv") }))
    False -> edits
  }
}

fn component_edits_gen(
  keys: List(String),
  total: Bool,
) -> qcheck.Generator(List(Edit)) {
  let max_edits = case total {
    True -> max_int(0, 4 - list.length(keys))
    False -> 4
  }
  qcheck.map(edit_list_gen(keys, max_edits), fn(edits) {
    totalized(edits, keys, total)
  })
}

fn deps_flags_gen() -> qcheck.Generator(List(Bool)) {
  qcheck.fixed_length_list_from(qcheck.bool(), 4)
}

fn p2_deps(flags: List(Bool)) -> List(String) {
  let candidates = list.append(component_keys(0), component_keys(1))
  list.filter_map(list.zip(candidates, flags), fn(entry) {
    case entry.1 {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

fn pool_gen(total: Bool) -> qcheck.Generator(List(ComponentSpec)) {
  let p0_keys = component_keys(0)
  let p1_keys = component_keys(1)
  let p2_keys = component_keys(2)
  let p0_edits = component_edits_gen(p0_keys, total)
  let p1_edits = component_edits_gen(p1_keys, total)
  let p2_edits = component_edits_gen(p2_keys, total)
  qcheck.map4(
    p0_edits,
    p1_edits,
    deps_flags_gen(),
    p2_edits,
    fn(e0, e1, flags, e2) {
      [
        ComponentSpec(
          name: pool_name(0),
          deps: [],
          provides: p0_keys,
          script: Script(edits: e0, raise_at: None, reason: ""),
        ),
        ComponentSpec(
          name: pool_name(1),
          deps: [pool_key(0)],
          provides: p1_keys,
          script: Script(edits: e1, raise_at: None, reason: ""),
        ),
        ComponentSpec(
          name: pool_name(2),
          deps: p2_deps(flags),
          provides: p2_keys,
          script: Script(edits: e2, raise_at: None, reason: ""),
        ),
      ]
    },
  )
}

fn raw_op_gen() -> qcheck.Generator(RawOp) {
  let insert_spec =
    qcheck.map(qcheck.bounded_int(0, 2), fn(arg) { RawOp(kind: 0, arg: arg) })
  let insert_anon =
    qcheck.map(qcheck.bounded_int(0, 2), fn(arg) { RawOp(kind: 1, arg: arg) })
  let retire_any =
    qcheck.map(qcheck.bounded_int(0, 5), fn(arg) { RawOp(kind: 2, arg: arg) })
  let remove_any =
    qcheck.map(qcheck.bounded_int(0, 5), fn(arg) { RawOp(kind: 3, arg: arg) })
  qcheck.from_weighted_generators(#(3, insert_spec), [
    #(3, insert_anon),
    #(1, retire_any),
    #(1, remove_any),
  ])
}

fn raw_ops_gen() -> qcheck.Generator(List(RawOp)) {
  qcheck.generic_list(raw_op_gen(), qcheck.bounded_int(0, 8))
}

fn raw_ref(arg: Int) -> Result(Ref, Int) {
  case arg {
    0 -> Ok(Named(pool_name(0)))
    1 -> Ok(Named(pool_name(1)))
    2 -> Ok(Named(pool_name(2)))
    3 -> Ok(Anon(0))
    4 -> Ok(Anon(1))
    5 -> Ok(Anon(2))
    other -> Error(other)
  }
}

fn spec_present(specs: List(String), spec: String) -> Bool {
  list.contains(specs, spec)
}

fn remove_first_by_ref(refs: List(LiveRef), target: Ref) -> List(LiveRef) {
  list.filter(refs, fn(live) { live.ref != target })
}

fn find_ref(refs: List(LiveRef), target: Ref) -> Result(LiveRef, Nil) {
  list.find(refs, fn(live) { live.ref == target })
}

fn set_retired(refs: List(LiveRef), target: Ref) -> List(LiveRef) {
  list.map(refs, fn(live) {
    case live.ref == target {
      True -> LiveRef(..live, retired: True)
      False -> live
    }
  })
}

fn build_orchestration(ops: List(RawOp)) -> List(Orchestration) {
  build_ops(ops, [], [], [], 0)
}

fn build_ops(
  ops: List(RawOp),
  specs: List(String),
  refs: List(LiveRef),
  acc: List(Orchestration),
  anon_count: Int,
) -> List(Orchestration) {
  case ops {
    [] -> list.reverse(acc)
    [RawOp(kind, arg), ..rest] ->
      case kind {
        0 ->
          case arg <= 2 && !spec_present(specs, pool_name(arg)) {
            True -> {
              let spec = pool_name(arg)
              let live = LiveRef(ref: Named(spec), spec: spec, retired: False)
              build_ops(
                rest,
                [spec, ..specs],
                [live, ..refs],
                [InsertSpec(spec), ..acc],
                anon_count,
              )
            }
            False -> build_ops(rest, specs, refs, acc, anon_count)
          }
        1 ->
          case arg <= 2 && !spec_present(specs, pool_name(arg)) {
            True -> {
              let spec = pool_name(arg)
              let live =
                LiveRef(ref: Anon(anon_count), spec: spec, retired: False)
              build_ops(
                rest,
                [spec, ..specs],
                [live, ..refs],
                [InsertAnon(spec), ..acc],
                anon_count + 1,
              )
            }
            False -> build_ops(rest, specs, refs, acc, anon_count)
          }
        2 ->
          case raw_ref(arg) {
            Ok(ref) ->
              case find_ref(refs, ref) {
                Error(Nil) -> build_ops(rest, specs, refs, acc, anon_count)
                Ok(live) ->
                  case live.retired {
                    True -> build_ops(rest, specs, refs, acc, anon_count)
                    False ->
                      build_ops(
                        rest,
                        specs,
                        set_retired(refs, ref),
                        [RetireSpec(ref), ..acc],
                        anon_count,
                      )
                  }
              }
            Error(_) -> build_ops(rest, specs, refs, acc, anon_count)
          }
        _ ->
          case raw_ref(arg) {
            Ok(ref) ->
              case find_ref(refs, ref) {
                Error(Nil) -> build_ops(rest, specs, refs, acc, anon_count)
                Ok(live) ->
                  case live.retired {
                    False -> build_ops(rest, specs, refs, acc, anon_count)
                    True ->
                      build_ops(
                        rest,
                        list.filter(specs, fn(spec) { spec != live.spec }),
                        remove_first_by_ref(refs, ref),
                        [RemoveSpec(ref), ..acc],
                        anon_count,
                      )
                  }
              }
            Error(_) -> build_ops(rest, specs, refs, acc, anon_count)
          }
      }
  }
}

fn scripts_max_len(components: List(ComponentSpec)) -> Int {
  list.fold(components, 0, fn(acc, spec) {
    let ComponentSpec(_, _, _, Script(edits, _, _)) = spec
    max_int(acc, list.length(edits))
  })
}

fn scenario_of(components: List(ComponentSpec), ops: List(RawOp)) -> Scenario {
  Scenario(
    components: components,
    orchestration: build_orchestration(ops),
    max_script_len: scripts_max_len(components),
  )
}

pub fn scenario_gen() -> qcheck.Generator(Scenario) {
  qcheck.map2(pool_gen(False), raw_ops_gen(), scenario_of)
}

pub fn total_scenario_gen() -> qcheck.Generator(Scenario) {
  qcheck.map2(pool_gen(True), raw_ops_gen(), scenario_of)
}

pub fn pool_scenario_gen() -> qcheck.Generator(Scenario) {
  qcheck.map(pool_gen(False), fn(components) {
    Scenario(
      components: components,
      orchestration: [],
      max_script_len: scripts_max_len(components),
    )
  })
}

pub fn illegal_event_gen() -> qcheck.Generator(IllegalEvent) {
  qcheck.from_generators(qcheck.map(spec_name_gen(), IllegalDuplicateInsert), [
    qcheck.map(spec_name_gen(), IllegalProviderConflict),
    qcheck.return(IllegalUnknownRetire(name: "ghost")),
    qcheck.return(IllegalUnknownRemove(name: "ghost")),
  ])
}

pub fn scenario_with_illegals_gen() -> qcheck.Generator(
  #(Scenario, List(IllegalEvent)),
) {
  qcheck.map2(
    scenario_gen(),
    qcheck.generic_list(illegal_event_gen(), qcheck.bounded_int(0, 2)),
    fn(scenario, illegals) { #(scenario, illegals) },
  )
}

pub fn illegal_case_gen() -> qcheck.Generator(IllegalCase) {
  qcheck.from_generators(qcheck.map(value_gen(), IllegalUndeclaredUpdate), [
    qcheck.return(IllegalDuplicateName),
    qcheck.map(qcheck.bool(), IllegalProviderConflictCase),
    qcheck.return(IllegalRemoveNotRetired),
    qcheck.return(IllegalRemoveNotInactive),
    qcheck.return(IllegalRemoveNonEmptyBindings),
    qcheck.return(IllegalRemoveWithChild),
    qcheck.return(IllegalRetireAgain),
    qcheck.return(IllegalUnknownRetireCase),
    qcheck.return(IllegalUnknownRemoveCase),
    qcheck.return(IllegalNonReloadingAdvance),
    qcheck.return(IllegalNonReloadingFinish),
    qcheck.return(IllegalNonReloadingDivert),
    qcheck.return(IllegalNonReloadingDivertWithoutStep),
    qcheck.map(qcheck.bounded_int(0, 5), IllegalInvalidKey),
    qcheck.map(qcheck.bounded_int(0, 3), IllegalInvalidName),
  ])
}

pub fn raise_script_gen() -> qcheck.Generator(Script) {
  qcheck.map2(
    edit_list_gen([pool_key(0)], 4),
    qcheck.bounded_int(0, 4),
    fn(edits, raw_raise_at) {
      let len = list.length(edits)
      let raise_at = case raw_raise_at > len {
        True -> len
        False -> raw_raise_at
      }
      Script(edits: edits, raise_at: Some(raise_at), reason: "boom")
    },
  )
}

pub fn sentinel_gen() -> qcheck.Generator(Sentinel) {
  qcheck.from_generators(
    qcheck.map(value_gen(), fn(value) {
      SentinelYield(key: "ns/out", value: value)
    }),
    [
      qcheck.map(value_gen(), fn(value) {
        SentinelRaise(reason: "SENTINEL_" <> value)
      }),
    ],
  )
}

pub fn sentinel_iterator(
  sentinel: Sentinel,
  raw_provides: List(String),
) -> Result(Iterator, BuildError) {
  case sentinel {
    SentinelRaise(reason) ->
      Ok(iterator.from_fn(fn(_ctx) { Some(Raise(reason)) }))
    SentinelYield(raw_key, raw_value) -> {
      use provides <- result.try(parse_keys(raw_provides, InvalidProvidedKey))
      use key <- result.try(parse_edit_key(raw_key))
      let bound = dict.from_list([#(key, service_value.new(raw_value))])
      use accepted <- result.try(parse_update(provides, bound))
      Ok(
        iterator.from_fn(fn(_ctx) {
          Some(Yield(accepted, Withdraw(key), iterator.done()))
        }),
      )
    }
  }
}
