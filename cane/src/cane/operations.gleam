import cane/action
import cane/bindings
import cane/component.{type Component}
import cane/env.{
  type Entry, type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
}
import cane/error.{type Error}
import cane/instance.{
  type Instance, type InstanceData, Instance as InstanceCtor,
  InstanceData as InstanceDataCtor, active_parts, loading_parts, unloading_parts,
}
import cane/instance_name.{type InstanceName}
import cane/instance_phase.{
  type Active, type Inactive, type Loading, type Unloading,
  Active as ActivePhase, Inactive as InactivePhase, Loading as LoadingPhase,
  Unloading as UnloadingPhase,
}
import cane/iterator
import cane/providers
import cane/query
import cane/service_key.{type ServiceKey}
import cane/table.{sorted_keys}
import cane/undo.{type Undo}
import cane/update.{
  type Update, UndeclaredKey, matches_provides, new as update_new,
  provides as update_provides, table as update_table,
}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(left, right) {
    string.compare(service_key.to_string(left), service_key.to_string(right))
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

fn first_undeclared_key(
  update: Update,
  provides: List(ServiceKey),
) -> ServiceKey {
  let recorded = update_provides(update)
  let candidates =
    list.append(
      list.filter(sorted_keys(update_table(update)), fn(key) {
        !contains_key(provides, key)
      }),
      list.append(
        list.filter(recorded, fn(key) { !contains_key(provides, key) }),
        list.filter(provides, fn(key) { !contains_key(recorded, key) }),
      ),
    )
  let assert [first, ..] = candidates
  first
}

fn validate_update(
  update: Update,
  provides: List(ServiceKey),
  name: InstanceName,
) -> Result(Update, Error) {
  case matches_provides(update, provides) {
    True -> Ok(update)
    False ->
      Error(error.UndeclaredKey(
        name,
        UndeclaredKey(key: first_undeclared_key(update, provides)),
      ))
  }
}

fn validate_undo(
  undo_step: Undo,
  provides: List(ServiceKey),
  name: InstanceName,
) -> Result(Nil, Error) {
  case
    list.find(undo.written_keys(undo_step), fn(key) {
      !contains_key(provides, key)
    })
  {
    Ok(key) -> Error(error.UndeclaredUndoKey(name, key))
    Error(Nil) -> Ok(Nil)
  }
}

fn require_retired(
  data: InstanceData,
  name: InstanceName,
) -> Result(Nil, Error) {
  case data.retired {
    True -> Ok(Nil)
    False -> Error(error.NotRetired(name))
  }
}

fn require_bindings_empty(
  data: InstanceData,
  name: InstanceName,
) -> Result(Nil, Error) {
  case dict.is_empty(bindings.table(data.bindings)) {
    True -> Ok(Nil)
    False -> Error(error.BindingsNotEmpty(name))
  }
}

fn require_target_equals(
  target: Option(providers.Providers),
  required: providers.Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case providers.same(current, required) {
        True -> Ok(Nil)
        False -> Error(error.TargetDrifted(name))
      }
    None -> Error(error.TargetDrifted(name))
  }
}

fn require_target_differs(
  target: Option(providers.Providers),
  required: providers.Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case providers.same(current, required) {
        True -> Error(error.TargetUnchanged(name))
        False -> Ok(Nil)
      }
    None -> Ok(Nil)
  }
}

pub fn insert(
  env: Env,
  name: InstanceName,
  component: Component,
) -> Result(Env, Error) {
  use _ <- result.try(case first_duplicate(component.deps) {
    Some(key) -> Error(error.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case first_duplicate(component.provides) {
    Some(key) -> Error(error.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case env.has_name(env, name) {
    True -> Error(error.DuplicateName(name))
    False -> Ok(Nil)
  })
  use _ <- result.try(case first_conflict(env, component.provides) {
    Some(#(key, other)) -> Error(error.DuplicateProvider(key, other))
    None -> Ok(Nil)
  })
  let effect = iterator.owned_by(component.effect, name)
  let new_instance =
    instance.new(component.deps, component.provides, effect, instance.Root)
  Ok(env.put_inactive(env, name, new_instance))
}

pub fn insert_anonymous(
  env: Env,
  component: Component,
) -> Result(#(Env, InstanceName), Error) {
  let #(bumped, name) = env.next_name(env)
  use inserted <- result.try(insert(bumped, name, component))
  Ok(#(inserted, name))
}

fn retire_entry(env: Env, name: InstanceName, entry: Entry) -> Env {
  case entry {
    InactiveEntry(inst) -> env.put_inactive(env, name, instance.retire(inst))
    LoadingEntry(inst) -> env.put_loading(env, name, instance.retire(inst))
    ActiveEntry(inst) -> env.put_active(env, name, instance.retire(inst))
    UnloadingEntry(inst) -> env.put_unloading(env, name, instance.retire(inst))
  }
}

pub fn retire(env: Env, name: InstanceName) -> Result(Env, Error) {
  case env.find(env, name) {
    Some(entry) -> Ok(retire_entry(env, name, entry))
    None -> Error(error.UnknownInstance(name))
  }
}

pub fn remove(env: Env, name: InstanceName) -> Result(Env, Error) {
  case dict.get(env.inactive, name) {
    Ok(instance) -> {
      use _ <- result.try(require_retired(instance.data, name))
      use _ <- result.try(require_bindings_empty(instance.data, name))
      use _ <- result.try(case env.has_child(env, name) {
        True -> Error(error.RemovingWithChildren(name))
        False -> Ok(Nil)
      })
      Ok(env.remove_inactive(env, name))
    }
    Error(Nil) ->
      case env.find(env, name) {
        Some(_) -> Error(error.NotInactive(name))
        None -> Error(error.UnknownInstance(name))
      }
  }
}

pub fn start_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Inactive),
) -> Result(Env, Error) {
  use _ <- result.try(case instance.data.failure {
    Some(_) -> Error(error.Failed(name))
    None -> Ok(Nil)
  })
  use target <- result.try(query.required_providers(env, name))
  case target {
    None -> Error(error.TargetUnavailable(name))
    Some(providers) -> {
      let phase =
        LoadingPhase(
          iterator.owned_by(instance.data.effect, name),
          [],
          providers,
        )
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
  update: Update,
  undo_step: Undo,
  next: iterator.Iterator,
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(loading_instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  use accepted <- result.try(validate_update(
    update,
    loading_instance.data.provides,
    name,
  ))
  use _ <- result.try(validate_undo(
    undo_step,
    loading_instance.data.provides,
    name,
  ))
  let new_data =
    InstanceDataCtor(
      ..loading_instance.data,
      bindings: bindings.from_update(accepted),
    )
  let new_instance =
    InstanceCtor(
      new_data,
      LoadingPhase(
        iterator.owned_by(next, name),
        [undo_step, ..undo_stack],
        required,
      ),
    )
  Ok(env.put_loading(env, name, new_instance))
}

pub fn complete_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
) -> Result(#(Env, List(action.Action)), Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  let actions =
    bindings.table(instance.data.bindings)
    |> sorted_keys
    |> list.map(fn(key) { action.ExposeService(key, name) })
  let active = InstanceCtor(instance.data, ActivePhase(undo_stack, required))
  Ok(#(env.remove_loading(env, name) |> env.put_active(name, active), actions))
}

pub fn interrupt_loading(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  landed: Option(#(Update, Undo)),
) -> Result(Env, Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  case landed {
    None -> {
      let unloading =
        InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
      Ok(
        env.remove_loading(env, name)
        |> env.put_unloading(name, unloading),
      )
    }
    Some(#(update, undo)) -> {
      use accepted <- result.try(validate_update(
        update,
        instance.data.provides,
        name,
      ))
      use _ <- result.try(validate_undo(undo, instance.data.provides, name))
      let data =
        InstanceDataCtor(
          ..instance.data,
          bindings: bindings.from_update(accepted),
        )
      let unloading =
        InstanceCtor(data, UnloadingPhase([undo, ..undo_stack], required))
      Ok(
        env.remove_loading(env, name)
        |> env.put_unloading(name, unloading),
      )
    }
  }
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
) -> Result(#(Env, List(action.Action)), Error) {
  let #(undo_stack, required) = active_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  let actions =
    bindings.table(instance.data.bindings)
    |> sorted_keys
    |> list.map(fn(key) { action.UnexposeService(key, name) })
  let unloading =
    InstanceCtor(instance.data, UnloadingPhase(undo_stack, required))
  Ok(#(
    env.remove_active(env, name) |> env.put_unloading(name, unloading),
    actions,
  ))
}

pub fn finish_unloading(
  env: Env,
  name: InstanceName,
  instance: Instance(Unloading),
) -> Result(#(Env, List(action.Action)), Error) {
  use _ <- result.try(case query.has_dependents(env, name) {
    True -> Error(error.ReliedOn(name))
    False -> Ok(Nil)
  })
  let #(undo_stack, _required) = unloading_parts(instance)
  let restored =
    undo.apply_all(bindings.table(instance.data.bindings), undo_stack)
  use wrapped <- result.try(case update_new(instance.data.provides, restored) {
    Ok(update) -> Ok(update)
    Error(UndeclaredKey(key)) -> Error(error.UndeclaredUndoKey(name, key))
  })
  let data =
    InstanceDataCtor(..instance.data, bindings: bindings.from_update(wrapped))
  let inactive = InstanceCtor(data, InactivePhase)
  let actions =
    list.append(list.map(undo_stack, fn(undo) { action.RunUndo(name, undo) }), [
      action.StopComponent(name),
    ])
  Ok(#(
    env.remove_unloading(env, name) |> env.put_inactive(name, inactive),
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
  Ok(
    env.remove_loading(env, name)
    |> env.put_unloading(name, unloading),
  )
}
