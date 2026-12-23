import cane/kernel/env.{
  type Entry, type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, type Loading,
  type Unloading, Active as ActivePhase, Inactive as InactivePhase,
  Instance as InstanceCtor, InstanceData as InstanceDataCtor,
  Loading as LoadingPhase, Root, Unloading as UnloadingPhase, active_parts,
  loading_parts, new as instance_new, retire as instance_retire, unloading_parts,
}
import cane/kernel/query
import cane/model/changes.{
  type Undo, type Update, UndeclaredKey, apply_all, matches_provides,
  new as update_new, provides as update_provides, table as update_table,
  written_keys,
}
import cane/model/effect.{type Component}
import cane/model/identity.{type InstanceName, type ServiceKey, key_to_string}
import cane/model/protocol.{type Error}
import cane/model/values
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

fn first_undeclared_key(
  update: Update,
  provides: List(ServiceKey),
) -> ServiceKey {
  let recorded = update_provides(update)
  let candidates =
    list.append(
      list.filter(values.sorted_keys(update_table(update)), fn(key) {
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
      Error(protocol.UndeclaredKey(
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
    list.find(written_keys(undo_step), fn(key) { !contains_key(provides, key) })
  {
    Ok(key) -> Error(protocol.UndeclaredUndoKey(name, key))
    Error(Nil) -> Ok(Nil)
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

fn require_bindings_empty(
  data: InstanceData,
  name: InstanceName,
) -> Result(Nil, Error) {
  case dict.is_empty(update_table(data.bindings)) {
    True -> Ok(Nil)
    False -> Error(protocol.BindingsNotEmpty(name))
  }
}

fn require_target_equals(
  target: Option(values.Providers),
  required: values.Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case values.same(current, required) {
        True -> Ok(Nil)
        False -> Error(protocol.TargetDrifted(name))
      }
    None -> Error(protocol.TargetDrifted(name))
  }
}

fn require_target_differs(
  target: Option(values.Providers),
  required: values.Providers,
  name: InstanceName,
) -> Result(Nil, Error) {
  case target {
    Some(current) ->
      case values.same(current, required) {
        True -> Error(protocol.TargetUnchanged(name))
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
  use _ <- result.try(case first_conflict(env, component.provides) {
    Some(#(key, other)) -> Error(protocol.DuplicateProvider(key, other))
    None -> Ok(Nil)
  })
  let effect = effect.owned_by(component.effect, name)
  let new_instance =
    instance_new(component.deps, component.provides, effect, Root)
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

pub fn remove(env: Env, name: InstanceName) -> Result(Env, Error) {
  case dict.get(env.inactive, name) {
    Ok(instance) -> {
      use _ <- result.try(require_retired(instance.data, name))
      use _ <- result.try(require_bindings_empty(instance.data, name))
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
        LoadingPhase(effect.owned_by(instance.data.effect, name), [], providers)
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
  next: effect.Iterator,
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
  let new_data = InstanceDataCtor(..loading_instance.data, bindings: accepted)
  let new_instance =
    InstanceCtor(
      new_data,
      LoadingPhase(
        effect.owned_by(next, name),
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
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(_, undo_stack, required) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_equals(target, required, name))
  let actions =
    update_table(instance.data.bindings)
    |> values.sorted_keys
    |> list.map(fn(key) { protocol.ExposeService(key, name) })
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
      let data = InstanceDataCtor(..instance.data, bindings: accepted)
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
) -> Result(#(Env, List(protocol.Action)), Error) {
  let #(undo_stack, required) = active_parts(instance)
  use target <- result.try(query.required_providers(env, name))
  use _ <- result.try(require_target_differs(target, required, name))
  let actions =
    update_table(instance.data.bindings)
    |> values.sorted_keys
    |> list.map(fn(key) { protocol.UnexposeService(key, name) })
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
) -> Result(#(Env, List(protocol.Action)), Error) {
  use _ <- result.try(case query.has_dependents(env, name) {
    True -> Error(protocol.ReliedOn(name))
    False -> Ok(Nil)
  })
  let #(undo_stack, _required) = unloading_parts(instance)
  let restored = apply_all(update_table(instance.data.bindings), undo_stack)
  use wrapped <- result.try(case update_new(instance.data.provides, restored) {
    Ok(update) -> Ok(update)
    Error(UndeclaredKey(key)) -> Error(protocol.UndeclaredUndoKey(name, key))
  })
  let data = InstanceDataCtor(..instance.data, bindings: wrapped)
  let inactive = InstanceCtor(data, InactivePhase)
  let actions =
    list.append(
      list.map(undo_stack, fn(undo) { protocol.RunUndo(name, undo) }),
      [
        protocol.StopComponent(name),
      ],
    )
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
