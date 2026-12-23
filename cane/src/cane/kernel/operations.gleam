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
  RetireInstance, Withdraw, apply as apply_own_undo, dependency_values,
  service_table as delta_service_table,
}
import cane/model/effect.{type Component, type Iterator, owned_by}
import cane/model/identity.{type InstanceName, type ServiceKey, key_to_string}
import cane/model/protocol.{type Error}
import cane/model/values.{
  type Providers, type RawServiceTable, type ServiceTable, type ServiceValue,
  UndeclaredKey, get_provider, same_providers, set_value, sorted_keys, to_raw,
  verify,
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

fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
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
  provides: List(ServiceKey),
) -> Option(#(ServiceKey, InstanceName)) {
  let sorted_provides = sorted_service_keys(provides)
  case
    env.all_entries(env)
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

fn validate_service_table(
  provides: List(ServiceKey),
  table: ServiceTable,
  name: InstanceName,
) -> Result(ServiceTable, Error) {
  case verify(provides, to_raw(table)) {
    Ok(verified) -> Ok(verified)
    Error(undeclared) -> Error(protocol.UndeclaredKey(name, undeclared))
  }
}

fn validate_own_undo_key(
  key: ServiceKey,
  provides: List(ServiceKey),
  name: InstanceName,
) -> Result(Nil, Error) {
  case contains_key(provides, key) {
    True -> Ok(Nil)
    False -> Error(protocol.UndeclaredUndoKey(name, key))
  }
}

fn validate_undo(
  undo_step: Undo,
  provides: List(ServiceKey),
  deps: List(ServiceKey),
  name: InstanceName,
) -> Result(Nil, Error) {
  case undo_step {
    Withdraw(key) -> validate_own_undo_key(key, provides, name)
    Restore(key, _) -> validate_own_undo_key(key, provides, name)
    RestoreDependency(key, _) ->
      case contains_key(deps, key) {
        True -> Ok(Nil)
        False -> Error(protocol.UndeclaredUndoKey(name, key))
      }
    RetireInstance(_) -> Error(protocol.InvalidUndo(name))
    Custom(_) -> Ok(Nil)
  }
}

fn validate_dependency_key(
  key: ServiceKey,
  deps: List(ServiceKey),
  name: InstanceName,
) -> Result(Nil, Error) {
  case contains_key(deps, key) {
    True -> Ok(Nil)
    False -> Error(protocol.UndeclaredDependencyKey(name, key))
  }
}

fn resolve_provider(
  env: Env,
  name: InstanceName,
  providers: Providers,
  key: ServiceKey,
) -> Result(#(InstanceName, Entry), Error) {
  case get_provider(providers, key) {
    Error(Nil) -> Error(protocol.UnboundDependency(name, key))
    Ok(provider_name) ->
      case env.find(env, provider_name) {
        None -> Error(protocol.UnboundDependency(name, key))
        Some(entry) -> Ok(#(provider_name, entry))
      }
  }
}

fn validate_dependency_writes(
  env: Env,
  name: InstanceName,
  deps: List(ServiceKey),
  providers: Providers,
  writes: List(#(ServiceKey, ServiceValue)),
) -> Result(Nil, Error) {
  list.try_fold(writes, Nil, fn(_, write) {
    let #(key, _) = write
    use _ <- result.try(validate_dependency_key(key, deps, name))
    use #(_, entry) <- result.try(resolve_provider(env, name, providers, key))
    let table = to_raw(env.entry_data(entry).service_table)
    case dict.has_key(table, key) {
      True -> Ok(Nil)
      False -> Error(protocol.UnboundDependency(name, key))
    }
  })
}

fn apply_dependency_writes(
  env: Env,
  name: InstanceName,
  providers: Providers,
  writes: List(#(ServiceKey, ServiceValue)),
) -> Result(#(Env, List(Undo)), Error) {
  list.try_fold(writes, #(env, []), fn(state, write) {
    let #(current, undos) = state
    let #(key, value) = write
    use #(provider_name, entry) <- result.try(resolve_provider(
      current,
      name,
      providers,
      key,
    ))
    let provider_data = env.entry_data(entry)
    let current_table = to_raw(provider_data.service_table)
    use old_value <- result.try(case dict.get(current_table, key) {
      Ok(old) -> Ok(old)
      Error(Nil) -> Error(protocol.UnboundDependency(name, key))
    })
    use updated <- result.try(
      case
        set_value(
          provider_data.provides,
          provider_data.service_table,
          key,
          value,
        )
      {
        Ok(table) -> Ok(table)
        Error(_) -> Error(protocol.UnboundDependency(name, key))
      },
    )
    use next_env <- result.try(
      case env.set_service_table(current, provider_name, updated) {
        Ok(next) -> Ok(next)
        Error(Nil) -> Error(protocol.UnboundDependency(name, key))
      },
    )
    Ok(#(next_env, [RestoreDependency(key, old_value), ..undos]))
  })
}

fn apply_delta(
  env: Env,
  name: InstanceName,
  data: InstanceData,
  providers: Providers,
  delta: IterationDelta,
  undo_step: Undo,
) -> Result(#(Env, InstanceData, List(Undo)), Error) {
  let table = delta_service_table(delta)
  let writes = dependency_values(delta)
  use accepted <- result.try(validate_service_table(data.provides, table, name))
  use _ <- result.try(validate_undo(undo_step, data.provides, data.deps, name))
  use _ <- result.try(validate_dependency_writes(
    env,
    name,
    data.deps,
    providers,
    writes,
  ))
  use #(after_deps, dep_undos) <- result.try(apply_dependency_writes(
    env,
    name,
    providers,
    writes,
  ))
  let new_data = InstanceDataCtor(..data, service_table: accepted)
  Ok(#(after_deps, new_data, list.append(dep_undos, [undo_step])))
}

fn require_service_table_empty(
  data: InstanceData,
  name: InstanceName,
) -> Result(Nil, Error) {
  case dict.is_empty(to_raw(data.service_table)) {
    True -> Ok(Nil)
    False -> Error(protocol.ServiceTableNotEmpty(name))
  }
}

fn require_retired(
  data: InstanceData,
  name: InstanceName,
) -> Result(Nil, Error) {
  case data.retired {
    True -> Ok(Nil)
    False -> Error(protocol.NotRetired(name))
  }
}

fn require_target_equals(
  target: Option(Providers),
  required: Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case same_providers(current, required) {
        True -> Ok(Nil)
        False -> Error(protocol.TargetDrifted(name))
      }
    None -> Error(protocol.TargetDrifted(name))
  }
}

fn require_target_differs(
  target: Option(Providers),
  required: Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case same_providers(current, required) {
        True -> Error(protocol.TargetUnchanged(name))
        False -> Ok(Nil)
      }
    None -> Ok(Nil)
  }
}

fn insert_with_parent(
  env: Env,
  name: InstanceName,
  component: Component,
  parent: Parent,
) -> Result(Env, Error) {
  use _ <- result.try(case first_duplicate(component.deps) {
    Some(key) -> Error(protocol.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case first_duplicate(component.provides) {
    Some(key) -> Error(protocol.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case env.has_name(env, name) {
    True -> Error(protocol.DuplicateName(name))
    False -> Ok(Nil)
  })
  use _ <- result.try(case parent {
    Root -> Ok(Nil)
    Child(parent_name) ->
      case env.has_name(env, parent_name) {
        True -> Ok(Nil)
        False -> Error(protocol.UnknownInstance(parent_name))
      }
  })
  use _ <- result.try(case first_conflict(env, component.provides) {
    Some(#(key, other)) -> Error(protocol.DuplicateProvider(key, other))
    None -> Ok(Nil)
  })
  let effect = owned_by(component.effect, name)
  let new_instance =
    instance_new(component.deps, component.provides, effect, parent)
  Ok(env.put_inactive(env, name, new_instance))
}

pub fn insert(
  env: Env,
  name: InstanceName,
  component: Component,
) -> Result(Env, Error) {
  insert_with_parent(env, name, component, Root)
}

pub fn insert_child(
  env: Env,
  parent: InstanceName,
  name: InstanceName,
  component: Component,
) -> Result(Env, Error) {
  insert_with_parent(env, name, component, Child(parent))
}

pub fn insert_anonymous(
  env: Env,
  component: Component,
) -> Result(#(Env, InstanceName), Error) {
  let #(bumped, name) = env.next_name(env)
  use inserted <- result.try(insert(bumped, name, component))
  Ok(#(inserted, name))
}

pub fn instantiate(
  env: Env,
  parent: InstanceName,
  component: Component,
) -> Result(#(Env, InstanceName), Error) {
  case env.has_name(env, parent) {
    False -> Error(protocol.UnknownInstance(parent))
    True -> {
      let #(bumped, name) = env.next_name(env)
      use child_env <- result.try(insert_with_parent(
        bumped,
        name,
        component,
        Child(parent),
      ))
      Ok(#(child_env, name))
    }
  }
}

fn retire_entry(env: Env, name: InstanceName, entry: Entry) -> Env {
  case entry {
    InactiveEntry(inst) -> env.put_inactive(env, name, instance_retire(inst))
    LoadingEntry(inst) -> env.put_loading(env, name, instance_retire(inst))
    ActiveEntry(inst) -> env.put_active(env, name, instance_retire(inst))
    UnloadingEntry(inst) -> env.put_unloading(env, name, instance_retire(inst))
  }
}

pub fn retire(env: Env, name: InstanceName) -> Result(Env, Error) {
  case env.find(env, name) {
    Some(entry) -> Ok(retire_entry(env, name, entry))
    None -> Error(protocol.UnknownInstance(name))
  }
}

fn retire_if_present(env: Env, name: InstanceName) -> Env {
  case env.find(env, name) {
    Some(entry) -> retire_entry(env, name, entry)
    None -> env
  }
}

pub fn remove(env: Env, name: InstanceName) -> Result(Env, Error) {
  case dict.get(env.inactive, name) {
    Ok(instance) -> {
      use _ <- result.try(require_retired(instance.data, name))
      use _ <- result.try(require_service_table_empty(instance.data, name))
      use _ <- result.try(case env.has_child(env, name) {
        True -> Error(protocol.RemovingWithChildren(name))
        False -> Ok(Nil)
      })
      Ok(env.remove_inactive(env, name))
    }
    Error(Nil) ->
      case env.find(env, name) {
        Some(_) -> Error(protocol.NotInactive(name))
        None -> Error(protocol.UnknownInstance(name))
      }
  }
}

pub fn start_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Inactive),
) -> Result(Env, Error) {
  use _ <- result.try(case instance.data.failure {
    Some(_) -> Error(protocol.Failed(name))
    None -> Ok(Nil)
  })
  use target <- result.try(query.required_providers(env, name))
  case target {
    None -> Error(protocol.TargetUnavailable(name))
    Some(providers) -> {
      let phase =
        LoadingPhase(owned_by(instance.data.effect, name), [], providers)
      let loading_instance = InstanceCtor(instance.data, phase)
      Ok(
        env.remove_inactive(env, name)
        |> env.put_loading(name, loading_instance),
      )
    }
  }
}

pub fn apply_step(
  env: Env,
  name: InstanceName,
  loading_instance: Instance(Loading),
  delta: IterationDelta,
  undo_step: Undo,
  next: Iterator,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(loading_instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  use #(after_delta, data, new_undos) <- result.try(apply_delta(
    env,
    name,
    loading_instance.data,
    required,
    delta,
    undo_step,
  ))
  let phase =
    LoadingPhase(
      owned_by(next, name),
      list.append(new_undos, undo_stack),
      required,
    )
  let new_instance = InstanceCtor(data, phase)
  Ok(
    env.remove_loading(after_delta, name)
    |> env.put_loading(name, new_instance),
  )
}

pub fn apply_instantiate(
  env: Env,
  name: InstanceName,
  loading_instance: Instance(Loading),
  component: Component,
  next: fn(InstanceName) -> Iterator,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(loading_instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  use #(with_child, child_name) <- result.try(instantiate(env, name, component))
  let phase =
    LoadingPhase(
      owned_by(next(child_name), name),
      [RetireInstance(child_name), ..undo_stack],
      required,
    )
  let new_instance = InstanceCtor(loading_instance.data, phase)
  Ok(
    env.remove_loading(with_child, name)
    |> env.put_loading(name, new_instance),
  )
}

pub fn complete_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  let actions =
    instance.data.service_table
    |> to_raw
    |> sorted_keys
    |> list.map(fn(key) { protocol.ExposeService(key, name) })
  let active = InstanceCtor(instance.data, ActivePhase(undo_stack, required))
  Ok(#(env.remove_loading(env, name) |> env.put_active(name, active), actions))
}

pub fn interrupt_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  landed: Option(#(IterationDelta, Undo)),
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  case landed {
    None -> {
      let unloading =
        InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
      Ok(env.remove_loading(env, name) |> env.put_unloading(name, unloading))
    }
    Some(#(delta, undo_step)) -> {
      use #(after_delta, data, new_undos) <- result.try(apply_delta(
        env,
        name,
        instance.data,
        required,
        delta,
        undo_step,
      ))
      let unloading =
        InstanceCtor(
          data,
          UnloadingPhase(list.append(new_undos, undo_stack), required),
        )
      Ok(
        env.remove_loading(after_delta, name)
        |> env.put_unloading(name, unloading),
      )
    }
  }
}

pub fn interrupt_instantiate(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  component: Component,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  use #(with_child, child_name) <- result.try(instantiate(env, name, component))
  let unloading =
    InstanceCtor(
      instance.data,
      UnloadingPhase([RetireInstance(child_name), ..undo_stack], required),
    )
  Ok(
    env.remove_loading(with_child, name)
    |> env.put_unloading(name, unloading),
  )
}

pub fn abort_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
) -> Result(Env, Error) {
  interrupt_loading(env, name, instance, None)
}

pub fn stop_providing(
  env: Env,
  name: InstanceName,
  instance: Instance(Active),
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(undo_stack, required) = active_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  let actions =
    instance.data.service_table
    |> to_raw
    |> sorted_keys
    |> list.map(fn(key) { protocol.UnexposeService(key, name) })
  let unloading =
    InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
  Ok(#(
    env.remove_active(env, name) |> env.put_unloading(name, unloading),
    actions,
  ))
}

fn apply_unload_undo(
  env: Env,
  name: InstanceName,
  providers: Providers,
  own_table: RawServiceTable,
  undo: Undo,
) -> Result(#(Env, RawServiceTable), Error) {
  case undo {
    RestoreDependency(key, value) -> {
      use #(provider_name, entry) <- result.try(resolve_provider(
        env,
        name,
        providers,
        key,
      ))
      let provider_data = env.entry_data(entry)
      use updated <- result.try(
        case
          set_value(
            provider_data.provides,
            provider_data.service_table,
            key,
            value,
          )
        {
          Ok(table) -> Ok(table)
          Error(_) -> Error(protocol.UndeclaredUndoKey(name, key))
        },
      )
      use next_env <- result.try(
        case env.set_service_table(env, provider_name, updated) {
          Ok(next) -> Ok(next)
          Error(Nil) -> Error(protocol.UndeclaredUndoKey(name, key))
        },
      )
      Ok(#(next_env, own_table))
    }
    RetireInstance(child) -> Ok(#(retire_if_present(env, child), own_table))
    _ -> Ok(#(env, apply_own_undo(own_table, undo)))
  }
}

pub fn finish_unloading(
  env: Env,
  name: InstanceName,
  instance: Instance(Unloading),
) -> Result(#(Env, List(protocol.Action)), Error) {
  use _ <- result.try(case query.has_dependents(env, name) {
    True -> Error(protocol.ReliedOn(name))
    False -> Ok(Nil)
  })
  let #(undo_stack, providers) = unloading_parts(instance)
  use #(after_undo, own_table) <- result.try(
    list.try_fold(
      undo_stack,
      #(env, to_raw(instance.data.service_table)),
      fn(state, undo) {
        let #(current_env, current_table) = state
        apply_unload_undo(current_env, name, providers, current_table, undo)
      },
    ),
  )
  use verified <- result.try(case verify(instance.data.provides, own_table) {
    Ok(table) -> Ok(table)
    Error(UndeclaredKey(key: key)) ->
      Error(protocol.UndeclaredUndoKey(name, key))
  })
  let data = InstanceDataCtor(..instance.data, service_table: verified)
  let inactive = InstanceCtor(data, InactivePhase)
  let actions =
    list.append(
      list.map(undo_stack, fn(undo) { protocol.RunUndo(name, undo) }),
      [
        protocol.StopComponent(name),
      ],
    )
  Ok(#(
    env.remove_unloading(after_undo, name)
      |> env.put_inactive(name, inactive),
    actions,
  ))
}

pub fn fail_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  reason: String,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  let data = InstanceDataCtor(..instance.data, failure: Some(reason))
  let unloading = InstanceCtor(data, UnloadingPhase(undo_stack, required))
  Ok(env.remove_loading(env, name) |> env.put_unloading(name, unloading))
}
