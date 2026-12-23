import cane/kernel/env.{
  type Entry, type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
  entry_data,
}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, active_parts,
  loading_parts, unloading_parts,
}
import cane/model/effect.{type Context}
import cane/model/identity.{type InstanceName, type ServiceKey, name_to_string}
import cane/model/protocol.{type Error, UnknownInstance}
import cane/model/values.{
  type Providers, type ServiceTableView, type ServiceValue,
}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn sorted_entries(
  table: dict.Dict(InstanceName, a),
) -> List(#(InstanceName, a)) {
  table
  |> dict.to_list
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left.0), name_to_string(right.0))
  })
}

pub fn visible_services(env: Env) -> ServiceTableView {
  sorted_entries(env.active)
  |> list.fold(dict.new(), fn(services, entry) {
    dict.merge(services, values.to_raw(entry.1.data.service_table))
  })
  |> values.from_raw
}

pub fn provider_of(env: Env, key: ServiceKey) -> Option(InstanceName) {
  case
    sorted_entries(env.active)
    |> list.find(fn(entry) {
      dict.has_key(values.to_raw(entry.1.data.service_table), key)
    })
  {
    Ok(entry) -> Some(entry.0)
    Error(Nil) -> None
  }
}

pub fn deps_satisfied(env: Env, deps: List(ServiceKey)) -> Bool {
  let services = visible_services(env)
  list.all(deps, fn(key) { values.has_key(services, key) })
}

fn providers_for_deps(env: Env, deps: List(ServiceKey)) -> Providers {
  list.fold(deps, values.empty_providers(), fn(providers, key) {
    case provider_of(env, key) {
      Some(provider) -> dict.insert(providers, key, provider)
      None -> providers
    }
  })
}

fn required_providers_for(env: Env, data: InstanceData) -> Option(Providers) {
  case data.retired || !deps_satisfied(env, data.deps) {
    True -> None
    False -> Some(providers_for_deps(env, data.deps))
  }
}

pub fn required_providers(
  env: Env,
  name: InstanceName,
) -> Result(Option(Providers), Error) {
  case env.find(env, name) {
    None -> Error(UnknownInstance(name))
    Some(entry) -> Ok(required_providers_for(env, entry_data(entry)))
  }
}

pub fn entry_providers(entry: Entry) -> Option(Providers) {
  case entry {
    InactiveEntry(_) -> None
    LoadingEntry(instance) -> {
      let #(_, _, providers) = loading_parts(instance)
      Some(providers)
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
  target: InstanceName,
  other_name: InstanceName,
  other: Entry,
) -> Bool {
  case other_name == target {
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
  target: InstanceName,
) -> Bool {
  list.any(deps, fn(key) { provider_is(providers, key, target) })
}

fn provider_is(
  providers: Providers,
  key: ServiceKey,
  target: InstanceName,
) -> Bool {
  case values.get_provider(providers, key) {
    Ok(provider) -> provider == target
    Error(Nil) -> False
  }
}

pub fn has_dependents(env: Env, name: InstanceName) -> Bool {
  env.all_entries(env)
  |> list.any(fn(entry) { entry_depends_on(name, entry.0, entry.1) })
}

fn inactive_settled(env: Env, instance: Instance(Inactive)) -> Bool {
  case instance.data.failure {
    Some(_) -> True
    None ->
      case required_providers_for(env, instance.data) {
        None -> True
        Some(_) -> False
      }
  }
}

fn active_settled(env: Env, instance: Instance(Active)) -> Bool {
  case instance.data.failure {
    Some(_) -> True
    None -> {
      let #(_, providers) = active_parts(instance)
      case required_providers_for(env, instance.data) {
        Some(required) -> values.same_providers(required, providers)
        None -> False
      }
    }
  }
}

pub fn is_settled(env: Env) -> Bool {
  dict.is_empty(env.loading)
  && dict.is_empty(env.unloading)
  && list.all(dict.to_list(env.inactive), fn(entry) {
    inactive_settled(env, entry.1)
  })
  && list.all(dict.to_list(env.active), fn(entry) {
    active_settled(env, entry.1)
  })
}

fn find_entry(env: Env, name: InstanceName) -> Result(Entry, Nil) {
  case env.find(env, name) {
    Some(entry) -> Ok(entry)
    None -> Error(Nil)
  }
}

fn dep_value(
  env: Env,
  key: ServiceKey,
  providers: Providers,
) -> Result(ServiceValue, Nil) {
  use provider_name <- result.try(values.get_provider(providers, key))
  use entry <- result.try(find_entry(env, provider_name))
  case values.get(values.view(entry_data(entry).service_table), key) {
    Some(value) -> Ok(value)
    None -> Error(Nil)
  }
}

pub fn dep_values(
  env: Env,
  deps: List(ServiceKey),
  providers: Providers,
) -> ServiceTableView {
  list.fold(deps, dict.new(), fn(values_by_key, key) {
    case dep_value(env, key, providers) {
      Ok(value) -> dict.insert(values_by_key, key, value)
      Error(Nil) -> values_by_key
    }
  })
  |> values.from_raw
}

pub fn context_for(
  env: Env,
  name: InstanceName,
  providers: Providers,
) -> Result(Context, Error) {
  case env.find(env, name) {
    None -> Error(UnknownInstance(name))
    Some(entry) -> {
      let data = entry_data(entry)
      Ok(effect.new(
        name,
        values.view(data.service_table),
        providers,
        dep_values(env, data.deps, providers),
      ))
    }
  }
}

pub fn is_installed(env: Env, name: InstanceName) -> Bool {
  dict.has_key(env.loading, name)
  || dict.has_key(env.active, name)
  || dict.has_key(env.unloading, name)
}
