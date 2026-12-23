import cane/kernel/env.{
  type Entry, type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, type Loading,
  type Parent, type Unloading, Active as ActivePhase, Child,
  Inactive as InactivePhase, Instance as InstanceCtor,
  InstanceData as InstanceDataCtor, Loading as LoadingPhase, Root,
  Unloading as UnloadingPhase, active_parts, loading_parts, new as instance_new,
  retire as instance_retire, unloading_parts,
}
import cane/kernel/query
import cane/model/changes.{
  type IterationDelta, type Undo, Custom, Restore, RestoreDependency,
  RetireInstance, Withdraw, apply as apply_own_undo, dependency_entries,
  service_table as delta_service_table,
}
import cane/model/effect.{type Component, type Iterator, owned_by}
import cane/model/identity.{
  type InstanceId, type Namespace, type ServiceKey, id_namespace, instance_id,
  key_to_string,
}
import cane/model/protocol.{type Error}
import cane/model/values.{
  type EntryChange, type Providers, type RawServiceTable, type ServiceTable,
  DeleteEntry, SetEntry, UndeclaredKey, contains_key, get_provider,
  same_providers, set_entry, sorted_keys, to_raw, verify,
}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(left, right) {
    string.compare(key_to_string(left), key_to_string(right))
  })
}

fn first_duplicate(keys: List(ServiceKey)) -> Option(ServiceKey) {
  case keys {
    [] -> None
    [first, ..rest] ->
      case list.any(rest, fn(key) { key == first }) {
        True -> Some(first)
        False -> first_duplicate(rest)
      }
  }
}

fn first_conflict(
  env: Env,
  namespace: Namespace,
  provides: List(ServiceKey),
) -> Option(#(ServiceKey, InstanceId)) {
  let sorted_provides = sorted_service_keys(provides)
  case
    env.entries_in(env, namespace)
    |> list.find_map(fn(entry) {
      let other_provides = env.entry_data(entry.1).provides
      case
        list.find(sorted_provides, fn(key) { contains_key(other_provides, key) })
      {
        Ok(key) -> Ok(#(key, entry.0))
        Error(Nil) -> Error(Nil)
      }
    })
  {
    Ok(conflict) -> Some(conflict)
    Error(Nil) -> None
  }
}

fn self_dependency(
  deps: List(ServiceKey),
  provides: List(ServiceKey),
) -> Option(ServiceKey) {
  case list.find(deps, fn(key) { contains_key(provides, key) }) {
    Ok(key) -> Some(key)
    Error(Nil) -> None
  }
}

fn declared_provider(
  env: Env,
  namespace: Namespace,
  key: ServiceKey,
) -> Option(InstanceId) {
  case
    env.entries_in(env, namespace)
    |> list.find(fn(entry) {
      contains_key(env.entry_data(entry.1).provides, key)
    })
  {
    Ok(entry) -> Some(entry.0)
    Error(Nil) -> None
  }
}

fn reaches_provided(
  env: Env,
  namespace: Namespace,
  current: InstanceId,
  provided: List(ServiceKey),
  visited: List(InstanceId),
) -> Bool {
  case list.contains(visited, current) {
    True -> False
    False ->
      case env.find(env, current) {
        None -> False
        Some(entry) -> {
          let deps = env.entry_data(entry).deps
          case list.any(deps, fn(key) { contains_key(provided, key) }) {
            True -> True
            False ->
              list.any(deps, fn(key) {
                case declared_provider(env, namespace, key) {
                  Some(provider) ->
                    reaches_provided(env, namespace, provider, provided, [
                      current,
                      ..visited
                    ])
                  None -> False
                }
              })
          }
        }
      }
  }
}

fn cycle_key(
  env: Env,
  namespace: Namespace,
  deps: List(ServiceKey),
  provides: List(ServiceKey),
) -> Option(ServiceKey) {
  case
    list.find(deps, fn(dep) {
      case declared_provider(env, namespace, dep) {
        Some(provider) ->
          reaches_provided(env, namespace, provider, provides, [])
        None -> False
      }
    })
  {
    Ok(key) -> Some(key)
    Error(Nil) -> None
  }
}

fn validate_service_table(
  provides: List(ServiceKey),
  table: ServiceTable,
  id: InstanceId,
) -> Result(ServiceTable, Error) {
  case verify(provides, to_raw(table)) {
    Ok(verified) -> Ok(verified)
    Error(undeclared) -> Error(protocol.UndeclaredKey(id, undeclared))
  }
}

fn validate_dependency_key(
  key: ServiceKey,
  deps: List(ServiceKey),
  id: InstanceId,
) -> Result(Nil, Error) {
  case contains_key(deps, key) {
    True -> Ok(Nil)
    False -> Error(protocol.UndeclaredDependencyKey(id, key))
  }
}

fn resolve_provider(
  env: Env,
  id: InstanceId,
  providers: Providers,
  key: ServiceKey,
) -> Result(#(InstanceId, Entry), Error) {
  case get_provider(providers, key) {
    Error(Nil) -> Error(protocol.UnboundDependency(id, key))
    Ok(provider_id) ->
      case env.find(env, provider_id) {
        None -> Error(protocol.UnboundDependency(id, key))
        Some(entry) -> Ok(#(provider_id, entry))
      }
  }
}

fn validate_dependency_change(
  env: Env,
  id: InstanceId,
  deps: List(ServiceKey),
  providers: Providers,
  change: EntryChange,
) -> Result(Nil, Error) {
  case change {
    DeleteEntry(key) -> {
      use _ <- result.try(validate_dependency_key(key, deps, id))
      Error(protocol.DependencyKeyRemoval(id, key))
    }
    SetEntry(key, _) -> {
      use _ <- result.try(validate_dependency_key(key, deps, id))
      use #(_, entry) <- result.try(resolve_provider(env, id, providers, key))
      let table = to_raw(env.entry_data(entry).service_table)
      case dict.has_key(table, key) {
        True -> Ok(Nil)
        False -> Error(protocol.UnboundDependency(id, key))
      }
    }
  }
}

fn validate_dependency_changes(
  env: Env,
  id: InstanceId,
  deps: List(ServiceKey),
  providers: Providers,
  changes: List(EntryChange),
) -> Result(Nil, Error) {
  list.try_fold(changes, Nil, fn(_, change) {
    validate_dependency_change(env, id, deps, providers, change)
  })
}

fn apply_dependency_change(
  env: Env,
  id: InstanceId,
  providers: Providers,
  accumulated: List(Undo),
  change: EntryChange,
) -> Result(#(Env, List(Undo)), Error) {
  case change {
    DeleteEntry(key) -> Error(protocol.DependencyKeyRemoval(id, key))
    SetEntry(key, entry) -> {
      use #(provider_id, provider_entry) <- result.try(resolve_provider(
        env,
        id,
        providers,
        key,
      ))
      let provider_data = env.entry_data(provider_entry)
      let current_table = to_raw(provider_data.service_table)
      use old_entry <- result.try(case dict.get(current_table, key) {
        Ok(old) -> Ok(old)
        Error(Nil) -> Error(protocol.UnboundDependency(id, key))
      })
      use updated <- result.try(
        case
          set_entry(
            provider_data.provides,
            provider_data.service_table,
            key,
            entry,
          )
        {
          Ok(table) -> Ok(table)
          Error(_) -> Error(protocol.UnboundDependency(id, key))
        },
      )
      use next_env <- result.try(
        case env.set_service_table(env, provider_id, updated) {
          Ok(next) -> Ok(next)
          Error(Nil) -> Error(protocol.UnboundDependency(id, key))
        },
      )
      Ok(#(next_env, [RestoreDependency(key, old_entry), ..accumulated]))
    }
  }
}

fn apply_dependency_changes(
  env: Env,
  id: InstanceId,
  providers: Providers,
  changes: List(EntryChange),
) -> Result(#(Env, List(Undo)), Error) {
  list.try_fold(changes, #(env, []), fn(state, change) {
    let #(current, accumulated) = state
    apply_dependency_change(current, id, providers, accumulated, change)
  })
}

fn require_bound_providers(
  entry: Entry,
  providers: Providers,
  id: InstanceId,
) -> Result(Nil, Error) {
  case query.entry_providers(entry) {
    None -> Error(protocol.ProviderViewNotBound(id))
    Some(bound) ->
      case same_providers(bound, providers) {
        True -> Ok(Nil)
        False -> Error(protocol.ProviderViewNotBound(id))
      }
  }
}

/// 校验依赖键变更并合并到提供者现有服务表；只允许已声明且提供者表已有的键改值，
/// 新增与删除都会被拒绝。
pub fn write_dependencies(
  env: Env,
  id: InstanceId,
  providers: Providers,
  changes: List(EntryChange),
) -> Result(#(Env, List(Undo)), Error) {
  case env.find(env, id) {
    None -> Error(protocol.UnknownInstance(id))
    Some(entry) -> {
      use _ <- result.try(require_bound_providers(entry, providers, id))
      let data = env.entry_data(entry)
      use _ <- result.try(validate_dependency_changes(
        env,
        id,
        data.deps,
        providers,
        changes,
      ))
      apply_dependency_changes(env, id, providers, changes)
    }
  }
}

/// 旧表里的键一律恢复旧条目（条目是函数，无法判断是否真的改过）；新表独有的键移除。
fn own_table_inverses(
  old: RawServiceTable,
  new: RawServiceTable,
) -> List(Undo) {
  let restored =
    old
    |> dict.to_list
    |> list.sort(fn(left, right) {
      string.compare(key_to_string(left.0), key_to_string(right.0))
    })
    |> list.map(fn(entry) { Restore(entry.0, entry.1) })
  let withdrawn =
    new
    |> sorted_keys
    |> list.filter(fn(key) { !dict.has_key(old, key) })
    |> list.map(fn(key) { Withdraw(key) })
  list.append(restored, withdrawn)
}

fn apply_delta(
  env: Env,
  id: InstanceId,
  data: InstanceData,
  providers: Providers,
  delta: IterationDelta,
  custom: Option(fn() -> Nil),
) -> Result(#(Env, InstanceData, List(Undo)), Error) {
  let table = delta_service_table(delta)
  let changes =
    dependency_entries(delta)
    |> list.map(fn(entry) { SetEntry(entry.0, entry.1) })
  use accepted <- result.try(validate_service_table(data.provides, table, id))
  use _ <- result.try(validate_dependency_changes(
    env,
    id,
    data.deps,
    providers,
    changes,
  ))
  use #(after_deps, dep_undos) <- result.try(apply_dependency_changes(
    env,
    id,
    providers,
    changes,
  ))
  let own_undos =
    own_table_inverses(to_raw(data.service_table), to_raw(accepted))
  let custom_undos = case custom {
    Some(callback) -> [Custom(callback)]
    None -> []
  }
  let new_data = InstanceDataCtor(..data, service_table: accepted)
  Ok(#(
    after_deps,
    new_data,
    list.append(own_undos, list.append(dep_undos, custom_undos)),
  ))
}

fn require_service_table_empty(
  data: InstanceData,
  id: InstanceId,
) -> Result(Nil, Error) {
  case dict.is_empty(to_raw(data.service_table)) {
    True -> Ok(Nil)
    False -> Error(protocol.ServiceTableNotEmpty(id))
  }
}

fn require_retired(data: InstanceData, id: InstanceId) -> Result(Nil, Error) {
  case data.retired {
    True -> Ok(Nil)
    False -> Error(protocol.NotRetired(id))
  }
}

fn require_target_equals(
  target: Option(Providers),
  required: Providers,
  id: InstanceId,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case same_providers(current, required) {
        True -> Ok(Nil)
        False -> Error(protocol.TargetDrifted(id))
      }
    None -> Error(protocol.TargetDrifted(id))
  }
}

fn require_target_differs(
  target: Option(Providers),
  required: Providers,
  id: InstanceId,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case same_providers(current, required) {
        True -> Error(protocol.TargetUnchanged(id))
        False -> Ok(Nil)
      }
    None -> Ok(Nil)
  }
}

fn insert_with_parent(
  env: Env,
  id: InstanceId,
  component: Component,
  parent: Parent,
) -> Result(Env, Error) {
  let namespace = id_namespace(id)
  use _ <- result.try(case first_duplicate(component.deps) {
    Some(key) -> Error(protocol.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case first_duplicate(component.provides) {
    Some(key) -> Error(protocol.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case env.has_instance(env, id) {
    True -> Error(protocol.DuplicateName(id))
    False -> Ok(Nil)
  })
  use _ <- result.try(case parent {
    Root -> Ok(Nil)
    Child(parent_id) ->
      case
        id_namespace(parent_id) == namespace && env.has_instance(env, parent_id)
      {
        True -> Ok(Nil)
        False -> Error(protocol.UnknownInstance(parent_id))
      }
  })
  use _ <- result.try(case self_dependency(component.deps, component.provides) {
    Some(key) -> Error(protocol.SelfDependency(id, key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case first_conflict(env, namespace, component.provides) {
    Some(#(key, other)) -> Error(protocol.DuplicateProvider(key, other))
    None -> Ok(Nil)
  })
  use _ <- result.try(
    case cycle_key(env, namespace, component.deps, component.provides) {
      Some(key) -> Error(protocol.DependencyCycle(id, key))
      None -> Ok(Nil)
    },
  )
  let effect = owned_by(component.effect, id)
  let new_instance =
    instance_new(component.deps, component.provides, effect, parent)
  Ok(env.put_inactive(env, id, new_instance))
}

pub fn insert(
  env: Env,
  id: InstanceId,
  component: Component,
) -> Result(Env, Error) {
  insert_with_parent(env, id, component, Root)
}

pub fn insert_child(
  env: Env,
  id: InstanceId,
  parent: InstanceId,
  component: Component,
) -> Result(Env, Error) {
  insert_with_parent(env, id, component, Child(parent))
}

pub fn insert_anonymous(
  env: Env,
  namespace: Namespace,
  component: Component,
) -> Result(#(Env, InstanceId), Error) {
  let #(bumped, name) = env.next_name(env, namespace)
  let id = instance_id(namespace, name)
  use inserted <- result.try(insert(bumped, id, component))
  Ok(#(inserted, id))
}

pub fn instantiate(
  env: Env,
  parent: InstanceId,
  component: Component,
) -> Result(#(Env, InstanceId), Error) {
  case env.has_instance(env, parent) {
    False -> Error(protocol.UnknownInstance(parent))
    True -> {
      let namespace = id_namespace(parent)
      let #(bumped, name) = env.next_name(env, namespace)
      let id = instance_id(namespace, name)
      use child_env <- result.try(insert_with_parent(
        bumped,
        id,
        component,
        Child(parent),
      ))
      Ok(#(child_env, id))
    }
  }
}

fn retire_entry(env: Env, id: InstanceId, entry: Entry) -> Env {
  case entry {
    InactiveEntry(inst) -> env.put_inactive(env, id, instance_retire(inst))
    LoadingEntry(inst) -> env.put_loading(env, id, instance_retire(inst))
    ActiveEntry(inst) -> env.put_active(env, id, instance_retire(inst))
    UnloadingEntry(inst) -> env.put_unloading(env, id, instance_retire(inst))
  }
}

pub fn retire(env: Env, id: InstanceId) -> Result(Env, Error) {
  case env.find(env, id) {
    Some(entry) -> Ok(retire_entry(env, id, entry))
    None -> Error(protocol.UnknownInstance(id))
  }
}

fn retire_if_present(env: Env, id: InstanceId) -> Env {
  case env.find(env, id) {
    Some(entry) -> retire_entry(env, id, entry)
    None -> env
  }
}

pub fn remove(env: Env, id: InstanceId) -> Result(Env, Error) {
  case env.find(env, id) {
    None -> Error(protocol.UnknownInstance(id))
    Some(InactiveEntry(instance)) -> {
      use _ <- result.try(require_retired(instance.data, id))
      use _ <- result.try(require_service_table_empty(instance.data, id))
      use _ <- result.try(case env.has_child(env, id) {
        True -> Error(protocol.RemovingWithChildren(id))
        False -> Ok(Nil)
      })
      Ok(env.remove_inactive(env, id))
    }
    Some(_) -> Error(protocol.NotInactive(id))
  }
}

pub fn start_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Inactive),
) -> Result(Env, Error) {
  use _ <- result.try(case instance.data.failure {
    Some(_) -> Error(protocol.Failed(id))
    None -> Ok(Nil)
  })
  use target <- result.try(query.required_providers(env, id))
  case target {
    None -> Error(protocol.TargetUnavailable(id))
    Some(providers) -> {
      let phase =
        LoadingPhase(owned_by(instance.data.effect, id), [], providers)
      let loading_instance = InstanceCtor(instance.data, phase)
      Ok(
        env.remove_inactive(env, id)
        |> env.put_loading(id, loading_instance),
      )
    }
  }
}

pub fn apply_step(
  env: Env,
  id: InstanceId,
  loading_instance: Instance(Loading),
  delta: IterationDelta,
  custom: Option(fn() -> Nil),
  next: Iterator,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(loading_instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_equals(target, required, id))
  use #(after_delta, data, new_undos) <- result.try(apply_delta(
    env,
    id,
    loading_instance.data,
    required,
    delta,
    custom,
  ))
  let phase =
    LoadingPhase(
      owned_by(next, id),
      list.append(new_undos, undo_stack),
      required,
    )
  let new_instance = InstanceCtor(data, phase)
  Ok(
    env.remove_loading(after_delta, id)
    |> env.put_loading(id, new_instance),
  )
}

pub fn apply_instantiate(
  env: Env,
  id: InstanceId,
  loading_instance: Instance(Loading),
  component: Component,
  next: fn(InstanceId) -> Iterator,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(loading_instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_equals(target, required, id))
  use #(with_child, child_id) <- result.try(instantiate(env, id, component))
  let phase =
    LoadingPhase(
      owned_by(next(child_id), id),
      [RetireInstance(child_id), ..undo_stack],
      required,
    )
  let new_instance = InstanceCtor(loading_instance.data, phase)
  Ok(
    env.remove_loading(with_child, id)
    |> env.put_loading(id, new_instance),
  )
}

pub fn complete_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_equals(target, required, id))
  let actions =
    instance.data.service_table
    |> to_raw
    |> sorted_keys
    |> list.map(fn(key) { protocol.ExposeService(key, id) })
  let active = InstanceCtor(instance.data, ActivePhase(undo_stack, required))
  Ok(#(env.remove_loading(env, id) |> env.put_active(id, active), actions))
}

pub fn interrupt_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  landed: Option(#(IterationDelta, Option(fn() -> Nil))),
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_differs(target, required, id))
  case landed {
    None -> {
      let unloading =
        InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
      Ok(env.remove_loading(env, id) |> env.put_unloading(id, unloading))
    }
    Some(#(delta, custom)) -> {
      use #(after_delta, data, new_undos) <- result.try(apply_delta(
        env,
        id,
        instance.data,
        required,
        delta,
        custom,
      ))
      let unloading =
        InstanceCtor(
          data,
          UnloadingPhase(list.append(new_undos, undo_stack), required),
        )
      Ok(
        env.remove_loading(after_delta, id)
        |> env.put_unloading(id, unloading),
      )
    }
  }
}

pub fn interrupt_instantiate(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  component: Component,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_differs(target, required, id))
  use #(with_child, child_id) <- result.try(instantiate(env, id, component))
  let unloading =
    InstanceCtor(
      instance.data,
      UnloadingPhase([RetireInstance(child_id), ..undo_stack], required),
    )
  Ok(
    env.remove_loading(with_child, id)
    |> env.put_unloading(id, unloading),
  )
}

pub fn abort_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
) -> Result(Env, Error) {
  interrupt_loading(env, id, instance, None)
}

pub fn stop_providing(
  env: Env,
  id: InstanceId,
  instance: Instance(Active),
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(undo_stack, required) = active_parts(instance)
  use target <- result.try(query.required_providers(env, id))
  use _ <- result.try(require_target_differs(target, required, id))
  let actions =
    instance.data.service_table
    |> to_raw
    |> sorted_keys
    |> list.map(fn(key) { protocol.UnexposeService(key, id) })
  let unloading =
    InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
  Ok(#(env.remove_active(env, id) |> env.put_unloading(id, unloading), actions))
}

fn apply_unload_undo(
  env: Env,
  id: InstanceId,
  providers: Providers,
  own_table: RawServiceTable,
  undo: Undo,
) -> Result(#(Env, RawServiceTable, List(protocol.Action)), Error) {
  case undo {
    Custom(callback) ->
      Ok(#(env, own_table, [protocol.RunCustom(id, callback)]))
    Withdraw(_) -> Ok(#(env, apply_own_undo(own_table, undo), []))
    Restore(_, _) -> Ok(#(env, apply_own_undo(own_table, undo), []))
    RestoreDependency(key, entry) -> {
      use #(provider_id, provider_entry) <- result.try(resolve_provider(
        env,
        id,
        providers,
        key,
      ))
      let provider_data = env.entry_data(provider_entry)
      use updated <- result.try(
        case
          set_entry(
            provider_data.provides,
            provider_data.service_table,
            key,
            entry,
          )
        {
          Ok(table) -> Ok(table)
          Error(_) -> Error(protocol.UndeclaredUndoKey(id, key))
        },
      )
      use next_env <- result.try(
        case env.set_service_table(env, provider_id, updated) {
          Ok(next) -> Ok(next)
          Error(Nil) -> Error(protocol.UndeclaredUndoKey(id, key))
        },
      )
      Ok(#(next_env, own_table, []))
    }
    RetireInstance(child) -> Ok(#(retire_if_present(env, child), own_table, []))
  }
}

pub fn finish_unloading(
  env: Env,
  id: InstanceId,
  instance: Instance(Unloading),
) -> Result(#(Env, List(protocol.Action)), Error) {
  use _ <- result.try(case query.has_dependents(env, id) {
    True -> Error(protocol.ReliedOn(id))
    False -> Ok(Nil)
  })
  let #(undo_stack, providers) = unloading_parts(instance)
  use #(after_undo, own_table, custom_actions) <- result.try(
    list.try_fold(
      undo_stack,
      #(env, to_raw(instance.data.service_table), []),
      fn(state, undo) {
        let #(current_env, current_table, actions) = state
        use #(next_env, next_table, new_actions) <- result.try(
          apply_unload_undo(current_env, id, providers, current_table, undo),
        )
        Ok(#(next_env, next_table, list.append(actions, new_actions)))
      },
    ),
  )
  use verified <- result.try(case verify(instance.data.provides, own_table) {
    Ok(table) -> Ok(table)
    Error(UndeclaredKey(key: key)) -> Error(protocol.UndeclaredUndoKey(id, key))
  })
  let data = InstanceDataCtor(..instance.data, service_table: verified)
  let inactive = InstanceCtor(data, InactivePhase)
  let actions = list.append(custom_actions, [protocol.StopComponent(id)])
  Ok(#(
    env.remove_unloading(after_undo, id)
      |> env.put_inactive(id, inactive),
    actions,
  ))
}

pub fn fail_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  reason: String,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  let data = InstanceDataCtor(..instance.data, failure: Some(reason))
  let unloading = InstanceCtor(data, UnloadingPhase(undo_stack, required))
  Ok(env.remove_loading(env, id) |> env.put_unloading(id, unloading))
}
