import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, type Loading,
  type Unloading, Child, Instance as InstanceCtor,
  InstanceData as InstanceDataCtor, Root,
}
import cane/model/identity.{type InstanceName, generated, name_to_string}
import cane/model/values.{type ServiceTable}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Env {
  Env(
    inactive: Dict(InstanceName, Instance(Inactive)),
    loading: Dict(InstanceName, Instance(Loading)),
    active: Dict(InstanceName, Instance(Active)),
    unloading: Dict(InstanceName, Instance(Unloading)),
    next_generated: Int,
  )
}

pub type Entry {
  InactiveEntry(Instance(Inactive))
  LoadingEntry(Instance(Loading))
  ActiveEntry(Instance(Active))
  UnloadingEntry(Instance(Unloading))
}

pub fn empty() -> Env {
  Env(
    inactive: dict.new(),
    loading: dict.new(),
    active: dict.new(),
    unloading: dict.new(),
    next_generated: 0,
  )
}

pub fn entry_data(entry: Entry) -> InstanceData {
  case entry {
    InactiveEntry(instance) -> instance.data
    LoadingEntry(instance) -> instance.data
    ActiveEntry(instance) -> instance.data
    UnloadingEntry(instance) -> instance.data
  }
}

fn entries_of(
  table: Dict(InstanceName, a),
  wrap: fn(a) -> Entry,
) -> List(#(InstanceName, Entry)) {
  table
  |> dict.to_list
  |> list.map(fn(entry) { #(entry.0, wrap(entry.1)) })
}

pub fn all_entries(env: Env) -> List(#(InstanceName, Entry)) {
  list.append(
    entries_of(env.inactive, InactiveEntry),
    list.append(
      entries_of(env.loading, LoadingEntry),
      list.append(
        entries_of(env.active, ActiveEntry),
        entries_of(env.unloading, UnloadingEntry),
      ),
    ),
  )
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left.0), name_to_string(right.0))
  })
}

fn find_inactive(env: Env, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(env.inactive, name) {
    Ok(instance) -> Ok(InactiveEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_loading(env: Env, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(env.loading, name) {
    Ok(instance) -> Ok(LoadingEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_active(env: Env, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(env.active, name) {
    Ok(instance) -> Ok(ActiveEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_unloading(env: Env, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(env.unloading, name) {
    Ok(instance) -> Ok(UnloadingEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

pub fn find(env: Env, name: InstanceName) -> Option(Entry) {
  case
    list.find_map(
      [
        fn() { find_inactive(env, name) },
        fn() { find_loading(env, name) },
        fn() { find_active(env, name) },
        fn() { find_unloading(env, name) },
      ],
      fn(lookup) { lookup() },
    )
  {
    Ok(entry) -> Some(entry)
    Error(Nil) -> None
  }
}

pub fn has_name(env: Env, name: InstanceName) -> Bool {
  dict.has_key(env.inactive, name)
  || dict.has_key(env.loading, name)
  || dict.has_key(env.active, name)
  || dict.has_key(env.unloading, name)
}

pub fn has_child(env: Env, name: InstanceName) -> Bool {
  list.any(all_entries(env), fn(entry) {
    case entry_data(entry.1).parent {
      Child(parent) -> parent == name
      Root -> False
    }
  })
}

pub fn put_inactive(
  env: Env,
  name: InstanceName,
  instance: Instance(Inactive),
) -> Env {
  Env(..env, inactive: dict.insert(env.inactive, name, instance))
}

pub fn put_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
) -> Env {
  Env(..env, loading: dict.insert(env.loading, name, instance))
}

pub fn put_active(
  env: Env,
  name: InstanceName,
  instance: Instance(Active),
) -> Env {
  Env(..env, active: dict.insert(env.active, name, instance))
}

pub fn put_unloading(
  env: Env,
  name: InstanceName,
  instance: Instance(Unloading),
) -> Env {
  Env(..env, unloading: dict.insert(env.unloading, name, instance))
}

pub fn remove_inactive(env: Env, name: InstanceName) -> Env {
  Env(..env, inactive: dict.delete(env.inactive, name))
}

pub fn remove_loading(env: Env, name: InstanceName) -> Env {
  Env(..env, loading: dict.delete(env.loading, name))
}

pub fn remove_active(env: Env, name: InstanceName) -> Env {
  Env(..env, active: dict.delete(env.active, name))
}

pub fn remove_unloading(env: Env, name: InstanceName) -> Env {
  Env(..env, unloading: dict.delete(env.unloading, name))
}

fn with_service_table(
  instance: Instance(phase),
  service_table: ServiceTable,
) -> Instance(phase) {
  case instance {
    InstanceCtor(data, phase) ->
      InstanceCtor(
        InstanceDataCtor(..data, service_table: service_table),
        phase,
      )
  }
}

/// 替换指定实例的 ServiceTable，保持其生命周期阶段不变。
pub fn set_service_table(
  env: Env,
  name: InstanceName,
  service_table: ServiceTable,
) -> Result(Env, Nil) {
  case dict.get(env.inactive, name) {
    Ok(instance) ->
      Ok(put_inactive(env, name, with_service_table(instance, service_table)))
    Error(Nil) ->
      case dict.get(env.loading, name) {
        Ok(instance) ->
          Ok(put_loading(env, name, with_service_table(instance, service_table)))
        Error(Nil) ->
          case dict.get(env.active, name) {
            Ok(instance) ->
              Ok(put_active(
                env,
                name,
                with_service_table(instance, service_table),
              ))
            Error(Nil) ->
              case dict.get(env.unloading, name) {
                Ok(instance) ->
                  Ok(put_unloading(
                    env,
                    name,
                    with_service_table(instance, service_table),
                  ))
                Error(Nil) -> Error(Nil)
              }
          }
      }
  }
}

pub fn next_name(env: Env) -> #(Env, InstanceName) {
  let name = generated(env.next_generated)
  #(Env(..env, next_generated: env.next_generated + 1), name)
}
