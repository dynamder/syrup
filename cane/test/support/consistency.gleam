import cane/kernel/env.{type Entry, type Env, InactiveEntry, entry_data}
import cane/kernel/instance.{Child, Root}
import cane/kernel/query
import cane/model/identity.{
  type InstanceId, type ServiceKey, id_namespace, key_to_string,
}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub type Inconsistency {
  MissingParent(InstanceId, InstanceId)
  DuplicateProvider(InstanceId, InstanceId, ServiceKey)
  IncompleteBindings(InstanceId, ServiceKey)
  UnknownProvider(InstanceId, ServiceKey, InstanceId)
  ProviderNotStarted(InstanceId, ServiceKey, InstanceId)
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
  entries: List(#(InstanceId, Entry)),
) -> List(Inconsistency) {
  list.filter_map(entries, fn(entry) {
    let id = entry.0
    case entry_data(entry.1).parent {
      Root -> Error(Nil)
      Child(parent) ->
        case
          id_namespace(parent) == id_namespace(id)
          && env.has_instance(env, parent)
        {
          True -> Error(Nil)
          False -> Ok(MissingParent(id, parent))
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
  entries: List(#(InstanceId, Entry)),
) -> List(Inconsistency) {
  pairs(entries)
  |> list.flat_map(fn(pair) {
    let left_id = pair.0.0
    let left = entry_data(pair.0.1)
    let right_id = pair.1.0
    let right = entry_data(pair.1.1)
    case id_namespace(left_id) == id_namespace(right_id) {
      False -> []
      True ->
        left.provides
        |> list.filter(fn(key) { contains_key(right.provides, key) })
        |> sorted_service_keys
        |> list.map(fn(key) { DuplicateProvider(left_id, right_id, key) })
    }
  })
}

fn target_missing(
  env: Env,
  id: InstanceId,
  key: ServiceKey,
  target: InstanceId,
) -> Result(Inconsistency, Nil) {
  case
    id_namespace(target) == id_namespace(id) && env.has_instance(env, target)
  {
    True -> Error(Nil)
    False -> Ok(UnknownProvider(id, key, target))
  }
}

fn target_inactive(
  env: Env,
  id: InstanceId,
  key: ServiceKey,
  target: InstanceId,
) -> Result(Inconsistency, Nil) {
  case
    id_namespace(target) == id_namespace(id) && env.has_instance(env, target)
  {
    False -> Error(Nil)
    True ->
      case is_installed(env, target) {
        True -> Error(Nil)
        False -> Ok(ProviderNotStarted(id, key, target))
      }
  }
}

fn committed_violations(
  env: Env,
  entries: List(#(InstanceId, Entry)),
) -> List(Inconsistency) {
  list.flat_map(entries, fn(entry) {
    let id = entry.0
    let data = entry_data(entry.1)
    case query.entry_providers(entry.1) {
      None -> []
      Some(providers) -> {
        let missing =
          data.deps
          |> list.filter(fn(key) { !dict.has_key(providers, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { IncompleteBindings(id, key) })
        let extra =
          providers
          |> dict.keys
          |> list.filter(fn(key) { !contains_key(data.deps, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { IncompleteBindings(id, key) })
        let target_missing =
          providers
          |> dict.to_list
          |> list.filter_map(fn(pair) {
            target_missing(env, id, pair.0, pair.1)
          })
        let target_inactive =
          providers
          |> dict.to_list
          |> list.filter_map(fn(pair) {
            target_inactive(env, id, pair.0, pair.1)
          })
        list.append(
          list.append(missing, extra),
          list.append(target_missing, target_inactive),
        )
      }
    }
  })
}

fn is_installed(env: Env, id: InstanceId) -> Bool {
  case env.find(env, id) {
    Some(InactiveEntry(_)) -> False
    Some(_) -> True
    None -> False
  }
}

pub fn inconsistencies(env: Env) -> List(Inconsistency) {
  let entries = env.all_entries(env)
  list.append(
    parent_violations(env, entries),
    list.append(overlap_violations(entries), committed_violations(env, entries)),
  )
}
