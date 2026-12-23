import cane/kernel/env.{
  type Entry, type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
  entry_data,
}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, active_parts,
  loading_parts, loading_pending, unloading_parts,
}
import cane/model/identity.{
  type InstanceId, type Namespace, type ServiceKey, id_namespace, instance_id,
  name_to_string,
}
import cane/model/protocol.{
  type Error, type ReadError, InactiveAccess, MissingInstance, UndeclaredAccess,
  UnknownInstance,
}
import cane/model/values.{
  type Providers, type RawServiceTable, type ServiceEntry, type Value,
  contains_key,
}
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn active_entries_in(
  env: Env,
  namespace: Namespace,
) -> List(#(InstanceId, Instance(Active))) {
  env.node(env, namespace).active
  |> dict.to_list
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left.0), name_to_string(right.0))
  })
  |> list.map(fn(entry) { #(instance_id(namespace, entry.0), entry.1) })
}

pub fn visible_services(env: Env, namespace: Namespace) -> RawServiceTable {
  active_entries_in(env, namespace)
  |> list.fold(dict.new(), fn(services, entry) {
    dict.merge(services, values.to_raw(entry.1.data.service_table))
  })
}

pub fn provider_of(
  env: Env,
  namespace: Namespace,
  key: ServiceKey,
) -> Option(InstanceId) {
  case
    active_entries_in(env, namespace)
    |> list.find(fn(entry) {
      values.has_key(values.to_raw(entry.1.data.service_table), key)
    })
  {
    Ok(entry) -> Some(entry.0)
    Error(Nil) -> None
  }
}

pub fn deps_satisfied(
  env: Env,
  namespace: Namespace,
  deps: List(ServiceKey),
) -> Bool {
  let services = visible_services(env, namespace)
  list.all(deps, fn(key) { values.has_key(services, key) })
}

fn providers_for_deps(
  env: Env,
  namespace: Namespace,
  deps: List(ServiceKey),
) -> Providers {
  list.fold(deps, values.empty_providers(), fn(providers, key) {
    case provider_of(env, namespace, key) {
      Some(provider) -> dict.insert(providers, key, provider)
      None -> providers
    }
  })
}

fn required_providers_for(
  env: Env,
  id: InstanceId,
  data: InstanceData,
) -> Option(Providers) {
  let namespace = id_namespace(id)
  case data.retired || !deps_satisfied(env, namespace, data.deps) {
    True -> None
    False -> Some(providers_for_deps(env, namespace, data.deps))
  }
}

pub fn required_providers(
  env: Env,
  id: InstanceId,
) -> Result(Option(Providers), Error) {
  case env.find(env, id) {
    None -> Error(UnknownInstance(id))
    Some(entry) -> Ok(required_providers_for(env, id, entry_data(entry)))
  }
}

pub fn entry_providers(entry: Entry) -> Option(Providers) {
  case entry {
    InactiveEntry(_) -> None
    LoadingEntry(instance) -> {
      let #(_, _, committed) = loading_parts(instance)
      Some(committed)
    }
    ActiveEntry(instance) -> {
      let #(_, providers) = active_parts(instance)
      Some(providers)
    }
    UnloadingEntry(instance) -> {
      let #(_, providers) = unloading_parts(instance)
      Some(providers)
    }
  }
}

fn entry_depends_on(
  target: InstanceId,
  other_id: InstanceId,
  other: Entry,
) -> Bool {
  case other_id == target {
    True -> False
    False ->
      case entry_providers(other) {
        None -> False
        Some(providers) ->
          providers_reference(entry_data(other).deps, providers, target)
      }
  }
}

fn providers_reference(
  deps: List(ServiceKey),
  providers: Providers,
  target: InstanceId,
) -> Bool {
  list.any(deps, fn(key) { provider_is(providers, key, target) })
}

fn provider_is(
  providers: Providers,
  key: ServiceKey,
  target: InstanceId,
) -> Bool {
  case values.get_provider(providers, key) {
    Ok(provider) -> provider == target
    Error(Nil) -> False
  }
}

pub fn has_dependents(env: Env, id: InstanceId) -> Bool {
  env.all_entries(env)
  |> list.any(fn(entry) { entry_depends_on(id, entry.0, entry.1) })
}

pub fn dependents(env: Env, id: InstanceId) -> List(InstanceId) {
  env.all_entries(env)
  |> list.filter_map(fn(entry) {
    case entry_depends_on(id, entry.0, entry.1) {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

fn inactive_settled(
  env: Env,
  id: InstanceId,
  instance: Instance(Inactive),
) -> Bool {
  case instance.data.outcome {
    Some(_) -> True
    None ->
      case required_providers_for(env, id, instance.data) {
        None -> True
        Some(_) -> False
      }
  }
}

fn active_settled(
  env: Env,
  id: InstanceId,
  instance: Instance(Active),
) -> Bool {
  case instance.data.outcome {
    Some(_) -> True
    None -> {
      let #(_, providers) = active_parts(instance)
      case required_providers_for(env, id, instance.data) {
        Some(required) -> values.same_providers(required, providers)
        None -> False
      }
    }
  }
}

fn entry_settled(env: Env, id: InstanceId, entry: Entry) -> Bool {
  case entry {
    InactiveEntry(instance) -> inactive_settled(env, id, instance)
    ActiveEntry(instance) -> active_settled(env, id, instance)
    LoadingEntry(_) -> False
    UnloadingEntry(_) -> False
  }
}

pub fn is_settled(env: Env) -> Bool {
  env.all_entries(env)
  |> list.all(fn(entry) { entry_settled(env, entry.0, entry.1) })
}

fn dependents_quiescent(env: Env, id: InstanceId) -> Bool {
  env.all_entries(env)
  |> list.all(fn(entry) {
    case entry_depends_on(id, entry.0, entry.1) {
      True -> entry_quiescent(env, entry.0, entry.1)
      False -> True
    }
  })
}

fn entry_quiescent(env: Env, id: InstanceId, entry: Entry) -> Bool {
  case entry {
    LoadingEntry(instance) ->
      case loading_pending(instance) {
        Some(_) -> True
        None -> False
      }
    UnloadingEntry(_) ->
      case has_dependents(env, id) {
        True -> dependents_quiescent(env, id)
        False -> False
      }
    other -> entry_settled(env, id, other)
  }
}

/// 内核当前无法再推进的状态：已稳定，或加载实例的副作用已交给 runtime 等待结果。
pub fn is_quiescent(env: Env) -> Bool {
  env.all_entries(env)
  |> list.all(fn(entry) { entry_quiescent(env, entry.0, entry.1) })
}

fn find_entry(env: Env, id: InstanceId) -> Result(Entry, Nil) {
  case env.find(env, id) {
    Some(entry) -> Ok(entry)
    None -> Error(Nil)
  }
}

fn dep_entry(
  env: Env,
  key: ServiceKey,
  providers: Providers,
) -> Result(ServiceEntry, Nil) {
  use provider_id <- result.try(values.get_provider(providers, key))
  use entry <- result.try(find_entry(env, provider_id))
  case values.lookup(values.to_raw(entry_data(entry).service_table), key) {
    Some(found) -> Ok(found)
    None -> Error(Nil)
  }
}

/// 按实例当前 episode 绑定的提供者视图路由依赖键，并把 metadata 原样交给条目。
pub fn read(
  env: Env,
  id: InstanceId,
  key: ServiceKey,
  metadata: List(Dynamic),
) -> Result(Value, ReadError) {
  case env.find(env, id) {
    None -> Error(MissingInstance(id))
    Some(entry) -> {
      let data = entry_data(entry)
      case contains_key(data.deps, key) {
        False -> Error(UndeclaredAccess(id, key))
        True ->
          case entry_providers(entry) {
            None -> Error(InactiveAccess(id, key))
            Some(providers) ->
              case dep_entry(env, key, providers) {
                Ok(service_entry) -> Ok(service_entry(metadata))
                Error(Nil) -> Error(InactiveAccess(id, key))
              }
          }
      }
    }
  }
}
