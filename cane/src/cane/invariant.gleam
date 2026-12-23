import cane/env.{type Entry, type Env, entry_data}
import cane/instance.{Child, Root}
import cane/instance_name.{type InstanceName}
import cane/query
import cane/service_key.{type ServiceKey}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub type Violation {
  ParentMissing(InstanceName, InstanceName)
  ProvisionOverlap(InstanceName, InstanceName, ServiceKey)
  CommittedNotTotal(InstanceName, ServiceKey)
  CommittedTargetMissing(InstanceName, ServiceKey, InstanceName)
  CommittedTargetInactive(InstanceName, ServiceKey, InstanceName)
}

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(left, right) {
    string.compare(service_key.to_string(left), service_key.to_string(right))
  })
}

fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
}

fn parent_violations(
  env: Env,
  entries: List(#(InstanceName, Entry)),
) -> List(Violation) {
  list.filter_map(entries, fn(entry) {
    let name = entry.0
    case entry_data(entry.1).parent {
      Root -> Error(Nil)
      Child(parent) ->
        case env.has_name(env, parent) {
          True -> Error(Nil)
          False -> Ok(ParentMissing(name, parent))
        }
    }
  })
}

fn pairs(items: List(a)) -> List(#(a, a)) {
  case items {
    [] -> []
    [head, ..tail] ->
      list.append(list.map(tail, fn(other) { #(head, other) }), pairs(tail))
  }
}

fn overlap_violations(
  entries: List(#(InstanceName, Entry)),
) -> List(Violation) {
  pairs(entries)
  |> list.flat_map(fn(pair) {
    let left_name = pair.0.0
    let left = entry_data(pair.0.1)
    let right_name = pair.1.0
    let right = entry_data(pair.1.1)
    left.provides
    |> list.filter(fn(key) { contains_key(right.provides, key) })
    |> sorted_service_keys
    |> list.map(fn(key) { ProvisionOverlap(left_name, right_name, key) })
  })
}

fn target_missing(
  env: Env,
  name: InstanceName,
  key: ServiceKey,
  target: InstanceName,
) -> Result(Violation, Nil) {
  case env.has_name(env, target) {
    True -> Error(Nil)
    False -> Ok(CommittedTargetMissing(name, key, target))
  }
}

fn target_inactive(
  env: Env,
  name: InstanceName,
  key: ServiceKey,
  target: InstanceName,
) -> Result(Violation, Nil) {
  case env.has_name(env, target) {
    False -> Error(Nil)
    True ->
      case query.is_installed(env, target) {
        True -> Error(Nil)
        False -> Ok(CommittedTargetInactive(name, key, target))
      }
  }
}

fn committed_violations(
  env: Env,
  entries: List(#(InstanceName, Entry)),
) -> List(Violation) {
  list.flat_map(entries, fn(entry) {
    let name = entry.0
    let data = entry_data(entry.1)
    case query.entry_providers(entry.1) {
      None -> []
      Some(providers) -> {
        let missing =
          data.deps
          |> list.filter(fn(key) { !dict.has_key(providers, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { CommittedNotTotal(name, key) })
        let extra =
          providers
          |> dict.keys
          |> list.filter(fn(key) { !contains_key(data.deps, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { CommittedNotTotal(name, key) })
        let target_missing =
          providers
          |> dict.to_list
          |> list.filter_map(fn(pair) {
            target_missing(env, name, pair.0, pair.1)
          })
        let target_inactive =
          providers
          |> dict.to_list
          |> list.filter_map(fn(pair) {
            target_inactive(env, name, pair.0, pair.1)
          })
        list.append(
          list.append(missing, extra),
          list.append(target_missing, target_inactive),
        )
      }
    }
  })
}

pub fn violations(env: Env) -> List(Violation) {
  let entries = env.all_entries(env)
  list.append(
    parent_violations(env, entries),
    list.append(overlap_violations(entries), committed_violations(env, entries)),
  )
}
