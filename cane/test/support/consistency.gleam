import cane/kernel/env.{type Entry, type Env, entry_data}
import cane/kernel/instance.{Child, Root}
import cane/kernel/query
import cane/model/identity.{type InstanceName, type ServiceKey, key_to_string}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub type Inconsistency {
  MissingParent(InstanceName, InstanceName)
  DuplicateProvider(InstanceName, InstanceName, ServiceKey)
  IncompleteBindings(InstanceName, ServiceKey)
  UnknownProvider(InstanceName, ServiceKey, InstanceName)
  ProviderNotStarted(InstanceName, ServiceKey, InstanceName)
}

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(left, right) {
    string.compare(key_to_string(left), key_to_string(right))
  })
}

fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
}

fn parent_violations(
  env: Env,
  entries: List(#(InstanceName, Entry)),
) -> List(Inconsistency) {
  list.filter_map(entries, fn(entry) {
    let name = entry.0
    case entry_data(entry.1).parent {
      Root -> Error(Nil)
      Child(parent) ->
        case env.has_name(env, parent) {
          True -> Error(Nil)
          False -> Ok(MissingParent(name, parent))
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
) -> List(Inconsistency) {
  pairs(entries)
  |> list.flat_map(fn(pair) {
    let left_name = pair.0.0
    let left = entry_data(pair.0.1)
    let right_name = pair.1.0
    let right = entry_data(pair.1.1)
    left.provides
    |> list.filter(fn(key) { contains_key(right.provides, key) })
    |> sorted_service_keys
    |> list.map(fn(key) { DuplicateProvider(left_name, right_name, key) })
  })
}

fn target_missing(
  env: Env,
  name: InstanceName,
  key: ServiceKey,
  target: InstanceName,
) -> Result(Inconsistency, Nil) {
  case env.has_name(env, target) {
    True -> Error(Nil)
    False -> Ok(UnknownProvider(name, key, target))
  }
}

fn target_inactive(
  env: Env,
  name: InstanceName,
  key: ServiceKey,
  target: InstanceName,
) -> Result(Inconsistency, Nil) {
  case env.has_name(env, target) {
    False -> Error(Nil)
    True ->
      case is_installed(env, target) {
        True -> Error(Nil)
        False -> Ok(ProviderNotStarted(name, key, target))
      }
  }
}

fn committed_violations(
  env: Env,
  entries: List(#(InstanceName, Entry)),
) -> List(Inconsistency) {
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
          |> list.map(fn(key) { IncompleteBindings(name, key) })
        let extra =
          providers
          |> dict.keys
          |> list.filter(fn(key) { !contains_key(data.deps, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { IncompleteBindings(name, key) })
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

fn is_installed(env: Env, name: InstanceName) -> Bool {
  dict.has_key(env.loading, name)
  || dict.has_key(env.active, name)
  || dict.has_key(env.unloading, name)
}

pub fn inconsistencies(env: Env) -> List(Inconsistency) {
  let entries = env.all_entries(env)
  list.append(
    parent_violations(env, entries),
    list.append(overlap_violations(entries), committed_violations(env, entries)),
  )
}
