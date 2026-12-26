//// Pure environment registry, claims, dependency resolution, and scheduling.

import cane/component
import cane/component_id.{
  type ComponentId, type Generator, allocate, compare, new_generator,
}
import cane/effect.{type ComponentSchema, optional_keys, required_keys}
import cane/key.{type Key, type Namespace}
import cane/protocol.{
  type EnvError, type EnvState, InstantiateFailed, Stable, UnknownComponent,
  UnknownParent, Unstable,
}
import cane/provider_index.{
  type DependencyProviders, type ProviderIndex, claim, is_published,
  new_providers, publish, resolve, resolve_optional, restricted_to,
  withdraw_provider,
}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Lifecycle {
  LifecycleInactive
  LifecycleLoading
  LifecycleActive
  LifecycleUnloading
}

type Pending {
  PendingNone
  PendingLoad
  PendingStop
  PendingUnload
}

type Entry {
  Entry(
    handle: component.ComponentHandle,
    parent: Option(ComponentId),
    schema: ComponentSchema,
    life: Lifecycle,
    retired: Bool,
    blocked_dependency_providers: Option(DependencyProviders(ComponentId)),
    pending: Pending,
    committed_dependency_providers: DependencyProviders(ComponentId),
  )
}

/// `entries` is the component registry by id, including keyless and multi-key
/// components in every lifecycle state. `providers` is the ProviderIndex for
/// claims, publications, and dependency routing; binding values and operations
/// live in each component's local SymbolTable. Env keeps the registry,
/// lifecycle, and scheduling.
pub opaque type Env {
  Env(
    state: EnvState,
    entries: Dict(ComponentId, Entry),
    providers: ProviderIndex(ComponentId),
    ids: Generator,
  )
}

pub type Action {
  StartComponent(
    component.ComponentHandle,
    DependencyProviders(ComponentId),
    DependencyProviders(component.ComponentHandle),
  )
  UpdateDependencyProviders(
    component.ComponentHandle,
    DependencyProviders(ComponentId),
    DependencyProviders(component.ComponentHandle),
  )
  StopComponent(component.ComponentHandle)
  ContinueUnload(component.ComponentHandle)
  ShutdownComponent(ComponentId, component.ComponentHandle)
}

pub fn new() -> Env {
  Env(
    state: Stable,
    entries: dict.new(),
    providers: new_providers(),
    ids: new_generator(),
  )
}

pub fn state(env: Env) -> EnvState {
  env.state
}

/// Allocates the next runtime id without inserting a component; pair with
/// `insert_component` once the actor for that id starts.
pub fn allocate_id(env: Env) -> #(Env, ComponentId) {
  let #(id, ids) = allocate(env.ids)
  #(Env(..env, ids: ids), id)
}

/// Inserts a component using an id previously returned by `allocate_id`.
pub fn insert_component(
  env: Env,
  id: ComponentId,
  parent: Option(ComponentId),
  schema: ComponentSchema,
  handle: component.ComponentHandle,
) -> Env {
  let e =
    Entry(
      handle: handle,
      parent: parent,
      schema: schema,
      life: LifecycleInactive,
      retired: False,
      blocked_dependency_providers: None,
      pending: PendingNone,
      committed_dependency_providers: dict.new(),
    )
  Env(..env, state: Unstable, entries: dict.insert(env.entries, id, e))
}

pub fn validate_parent(
  env: Env,
  parent: Option(ComponentId),
) -> Result(Nil, EnvError) {
  case parent {
    None -> Ok(Nil)
    Some(id) ->
      case dict.get(env.entries, id) {
        Ok(e) ->
          case e.retired {
            True -> Error(UnknownParent(id))
            False -> Ok(Nil)
          }
        Error(_) -> Error(UnknownParent(id))
      }
  }
}

pub fn parent_of(
  env: Env,
  id: ComponentId,
) -> Result(Option(ComponentId), EnvError) {
  case dict.get(env.entries, id) {
    Ok(e) -> Ok(e.parent)
    Error(_) -> Error(UnknownComponent(id))
  }
}

pub fn validate_instantiate_parent(
  env: Env,
  parent: ComponentId,
) -> Result(Nil, EnvError) {
  case dict.get(env.entries, parent) {
    Error(_) -> Error(InstantiateFailed(parent, None, "parent does not exist"))
    Ok(e) ->
      case e.retired, e.life {
        True, _ -> Error(InstantiateFailed(parent, None, "parent retired"))
        False, LifecycleLoading -> Ok(Nil)
        False, LifecycleActive -> Ok(Nil)
        False, _ -> Error(InstantiateFailed(parent, None, "parent not serving"))
      }
  }
}

pub fn mark_retired(env: Env, id: ComponentId) -> Result(Env, EnvError) {
  case dict.has_key(env.entries, id) {
    True -> Ok(retire_subtree(env, id))
    False -> Error(UnknownComponent(id))
  }
}

pub fn retire_subtree(env: Env, root: ComponentId) -> Env {
  let retired_ids =
    dict.to_list(env.entries)
    |> list.filter(fn(pair: #(ComponentId, Entry)) -> Bool {
      reaches(env, pair.0, root)
    })
    |> list.map(fn(pair: #(ComponentId, Entry)) -> ComponentId { pair.0 })
  mark_retired_ids(env, retired_ids)
}

fn retire_descendants(env: Env, root: ComponentId) -> Env {
  let retired_ids =
    dict.to_list(env.entries)
    |> list.filter(fn(pair: #(ComponentId, Entry)) -> Bool {
      pair.0 != root && reaches(env, pair.0, root)
    })
    |> list.map(fn(pair: #(ComponentId, Entry)) -> ComponentId { pair.0 })
  mark_retired_ids(env, retired_ids)
}

fn mark_retired_ids(env: Env, ids: List(ComponentId)) -> Env {
  case ids {
    [] -> env
    _ -> {
      let entries =
        list.fold(
          ids,
          env.entries,
          fn(entries: Dict(ComponentId, Entry), id: ComponentId) -> Dict(
            ComponentId,
            Entry,
          ) {
            case dict.get(entries, id) {
              Error(_) -> entries
              Ok(e) -> dict.insert(entries, id, Entry(..e, retired: True))
            }
          },
        )
      Env(..env, state: Unstable, entries: entries)
    }
  }
}

pub fn handle(
  env: Env,
  id: ComponentId,
) -> Result(component.ComponentHandle, EnvError) {
  case dict.get(env.entries, id) {
    Ok(e) -> Ok(e.handle)
    Error(_) -> Error(UnknownComponent(id))
  }
}

pub fn loading_ack(env: Env, id: ComponentId) -> Env {
  change(env, id, fn(e: Entry) -> Entry {
    case e.pending {
      PendingLoad -> Entry(..e, pending: PendingNone)
      _ -> e
    }
  })
}

pub fn activate(env: Env, id: ComponentId, keys: List(Key)) -> Env {
  case dict.get(env.entries, id) {
    Error(_) -> env
    Ok(e) -> {
      let providers = publish(env.providers, id, e.schema.namespace, keys)
      change(
        Env(..env, state: Unstable, providers: providers),
        id,
        fn(e: Entry) -> Entry {
          let pending = case e.pending {
            PendingLoad -> PendingNone
            _ -> e.pending
          }
          Entry(..e, life: LifecycleActive, pending: pending)
        },
      )
    }
  }
}

pub fn enter_unloading(env: Env, id: ComponentId, block_retry: Bool) -> Env {
  let env =
    change(env, id, fn(e: Entry) -> Entry {
      let mark = case block_retry {
        False -> e.blocked_dependency_providers
        True ->
          case
            resolve_required_dependency_providers(
              env,
              e.schema.namespace,
              required_keys(e.schema.deps),
            )
          {
            Ok(dependency_providers) -> Some(dependency_providers)
            Error(_) -> e.blocked_dependency_providers
          }
      }
      let e =
        Entry(..e, life: LifecycleUnloading, blocked_dependency_providers: mark)
      Entry(..e, pending: PendingNone)
    })
  Env(..env, state: Unstable, providers: withdraw_provider(env.providers, id))
}

pub fn component_crashed(env: Env, id: ComponentId) -> Result(Env, Nil) {
  case dict.get(env.entries, id) {
    Error(_) -> Error(Nil)
    Ok(_) -> {
      let env =
        Env(
          ..env,
          state: Unstable,
          entries: dict.delete(env.entries, id),
          providers: withdraw_provider(env.providers, id),
        )
      Ok(retire_subtree(env, id))
    }
  }
}

pub fn became_inactive(env: Env, id: ComponentId) -> Env {
  env
  |> change(id, fn(e: Entry) -> Entry {
    Entry(
      ..e,
      life: LifecycleInactive,
      pending: PendingNone,
      committed_dependency_providers: dict.new(),
    )
  })
  |> retire_descendants(id)
}

pub fn current_dependency_providers(
  env: Env,
  id: ComponentId,
) -> Result(DependencyProviders(ComponentId), Nil) {
  case dict.get(env.entries, id) {
    Error(_) -> Error(Nil)
    Ok(e) ->
      resolve_dependency_providers(
        env,
        e.schema.namespace,
        required_keys(e.schema.deps),
        optional_keys(e.schema.deps),
      )
  }
}

pub fn lookup_touched(
  crashed: ComponentId,
  caller: ComponentId,
  provider: Option(ComponentId),
) -> Bool {
  crashed == caller || provider == Some(crashed)
}

pub fn is_published_provider_in(
  env: Env,
  namespace: Namespace,
  key: Key,
  provider: ComponentId,
) -> Bool {
  is_published(env.providers, namespace, key, provider)
  && case dict.get(env.entries, provider) {
    Ok(Entry(life: LifecycleActive, retired: False, ..)) -> True
    _ -> False
  }
}

pub fn component_namespace(
  env: Env,
  id: ComponentId,
) -> Result(Namespace, Nil) {
  case dict.get(env.entries, id) {
    Ok(e) -> Ok(e.schema.namespace)
    Error(_) -> Error(Nil)
  }
}

pub fn plan(env: Env) -> #(Env, List(Action)) {
  let #(env, stops) = drop_retired(env)
  let ids = dict.keys(env.entries) |> list.sort(compare)
  let #(env, actions) =
    list.fold(
      ids,
      #(env, []),
      fn(acc: #(Env, List(Action)), id: ComponentId) -> #(Env, List(Action)) {
        let #(env, actions) = acc
        case dict.get(env.entries, id) {
          Error(_) -> acc
          Ok(e) ->
            case decide(env, id, e) {
              #(env, None) -> #(env, actions)
              #(env, Some(a)) -> #(env, [a, ..actions])
            }
        }
      },
    )
  #(env, list.append(stops, list.reverse(actions)))
}

pub fn is_quiescent(env: Env) -> Bool {
  env.entries
  |> dict.values
  |> list.all(fn(e: Entry) -> Bool {
    case e.pending, e.retired, e.life {
      PendingNone, False, LifecycleActive -> True
      PendingNone, False, LifecycleInactive -> True
      _, _, _ -> False
    }
  })
}

pub fn quiesce(env: Env) -> Env {
  Env(..env, state: Stable)
}

fn drop_retired(env: Env) -> #(Env, List(Action)) {
  dict.to_list(env.entries)
  |> list.fold(
    #(env, []),
    fn(acc: #(Env, List(Action)), pair: #(ComponentId, Entry)) -> #(
      Env,
      List(Action),
    ) {
      let #(id, e) = pair
      case e.retired, e.life {
        True, LifecycleInactive -> {
          let #(next, stops) = acc
          let next = Env(..next, entries: dict.delete(next.entries, id))
          #(next, [ShutdownComponent(id, e.handle), ..stops])
        }
        _, _ -> acc
      }
    },
  )
}

fn decide(env: Env, id: ComponentId, e: Entry) -> #(Env, Option(Action)) {
  case e.pending, e.life {
    PendingNone, LifecycleInactive ->
      case
        resolve_dependency_providers(
          env,
          e.schema.namespace,
          required_keys(e.schema.deps),
          optional_keys(e.schema.deps),
        )
      {
        Error(_) -> #(env, None)
        Ok(dependency_providers) ->
          start_inactive(env, id, e, dependency_providers)
      }
    PendingNone, LifecycleLoading -> live(env, id, e)
    PendingNone, LifecycleActive -> live(env, id, e)
    PendingNone, LifecycleUnloading ->
      case has_dependents(env, id, e.schema.namespace, e.schema.provides) {
        True -> #(env, None)
        False -> {
          let e = Entry(..e, pending: PendingUnload)
          #(put(env, id, e), Some(ContinueUnload(e.handle)))
        }
      }
    _, _ -> #(env, None)
  }
}

fn start_inactive(
  env: Env,
  id: ComponentId,
  e: Entry,
  dependency_providers: DependencyProviders(ComponentId),
) -> #(Env, Option(Action)) {
  let blocked = case e.blocked_dependency_providers {
    Some(blocked_providers) ->
      restricted_to(blocked_providers, required_keys(e.schema.deps))
      == restricted_to(dependency_providers, required_keys(e.schema.deps))
    None -> False
  }
  case blocked {
    True -> #(env, None)
    False ->
      case claim(env.providers, id, e.schema.namespace, e.schema.provides) {
        Error(_) -> #(env, None)
        Ok(providers) -> {
          let e =
            Entry(
              ..e,
              life: LifecycleLoading,
              blocked_dependency_providers: None,
              pending: PendingLoad,
              committed_dependency_providers: dependency_providers,
            )
          #(
            put(Env(..env, providers: providers), id, e),
            Some(StartComponent(
              e.handle,
              dependency_providers,
              dependency_refs(env, dependency_providers),
            )),
          )
        }
      }
  }
}

fn live(env: Env, id: ComponentId, e: Entry) -> #(Env, Option(Action)) {
  let required = required_keys(e.schema.deps)
  let optional = optional_keys(e.schema.deps)
  let resolved =
    resolve_required_dependency_providers(env, e.schema.namespace, required)
  let dead =
    e.retired
    || case resolved {
      Error(_) -> True
      Ok(required_providers) ->
        required_providers
        != restricted_to(e.committed_dependency_providers, required)
    }
  case dead {
    True -> {
      let e = Entry(..e, pending: PendingStop)
      #(put(env, id, e), Some(StopComponent(e.handle)))
    }
    False ->
      case e.life, resolved {
        LifecycleActive, Ok(required_providers) ->
          notify_optional_dependency_providers(
            env,
            id,
            e,
            required_providers,
            optional,
          )
        _, _ -> #(env, None)
      }
  }
}

fn notify_optional_dependency_providers(
  env: Env,
  id: ComponentId,
  e: Entry,
  required_providers: DependencyProviders(ComponentId),
  optional: List(Key),
) -> #(Env, Option(Action)) {
  let current =
    resolve_optional_dependencies(
      env,
      e.schema.namespace,
      optional,
      required_providers,
    )
  let unchanged =
    restricted_to(current, optional)
    == restricted_to(e.committed_dependency_providers, optional)
  case unchanged {
    True -> #(env, None)
    False -> {
      let e = Entry(..e, committed_dependency_providers: current)
      #(
        put(env, id, e),
        Some(UpdateDependencyProviders(
          e.handle,
          current,
          dependency_refs(env, current),
        )),
      )
    }
  }
}

fn dependency_refs(
  env: Env,
  providers: DependencyProviders(ComponentId),
) -> DependencyProviders(component.ComponentHandle) {
  providers
  |> dict.to_list
  |> list.fold(
    dict.new(),
    fn(
      acc: DependencyProviders(component.ComponentHandle),
      pair: #(Key, ComponentId),
    ) -> DependencyProviders(component.ComponentHandle) {
      let #(key, provider) = pair
      case dict.get(env.entries, provider) {
        Ok(e) -> dict.insert(acc, key, e.handle)
        Error(_) -> acc
      }
    },
  )
}

fn put(env: Env, id: ComponentId, e: Entry) -> Env {
  Env(..env, entries: dict.insert(env.entries, id, e))
}

fn change(env: Env, id: ComponentId, update: fn(Entry) -> Entry) -> Env {
  case dict.get(env.entries, id) {
    Error(_) -> env
    Ok(e) -> put(env, id, update(e))
  }
}

fn resolve_dependency_providers(
  env: Env,
  namespace: Namespace,
  required: List(Key),
  optional: List(Key),
) -> Result(DependencyProviders(ComponentId), Nil) {
  case resolve_required_dependency_providers(env, namespace, required) {
    Error(_) -> Error(Nil)
    Ok(required_providers) ->
      Ok(resolve_optional_dependencies(
        env,
        namespace,
        optional,
        required_providers,
      ))
  }
}

fn resolve_required_dependency_providers(
  env: Env,
  namespace: Namespace,
  deps: List(Key),
) -> Result(DependencyProviders(ComponentId), Nil) {
  case resolve(env.providers, namespace, deps) {
    Error(_) -> Error(Nil)
    Ok(providers) ->
      list.try_fold(
        deps,
        dict.new(),
        fn(acc: Dict(Key, ComponentId), key: Key) -> Result(
          Dict(Key, ComponentId),
          Nil,
        ) {
          case dict.get(providers, key) {
            Error(_) -> Error(Nil)
            Ok(provider) ->
              case is_active_provider(env, provider) {
                True -> Ok(dict.insert(acc, key, provider))
                False -> Error(Nil)
              }
          }
        },
      )
  }
}

fn resolve_optional_dependencies(
  env: Env,
  namespace: Namespace,
  keys: List(Key),
  initial: DependencyProviders(ComponentId),
) -> DependencyProviders(ComponentId) {
  let published = resolve_optional(env.providers, namespace, keys)
  list.fold(keys, initial, fn(acc: Dict(Key, ComponentId), key: Key) -> Dict(
    Key,
    ComponentId,
  ) {
    case dict.get(published, key) {
      Error(_) -> acc
      Ok(provider) ->
        case is_active_provider(env, provider) {
          True -> dict.insert(acc, key, provider)
          False -> acc
        }
    }
  })
}

fn is_active_provider(env: Env, provider: ComponentId) -> Bool {
  case dict.get(env.entries, provider) {
    Ok(Entry(life: LifecycleActive, retired: False, ..)) -> True
    _ -> False
  }
}

fn has_dependents(
  env: Env,
  id: ComponentId,
  namespace: Namespace,
  provides: List(Key),
) -> Bool {
  env.entries
  |> dict.to_list
  |> list.any(fn(pair: #(ComponentId, Entry)) -> Bool {
    let #(other_id, other) = pair
    other_id != id
    && other.life != LifecycleInactive
    && other.schema.namespace == namespace
    && shares(required_keys(other.schema.deps), provides)
  })
}

fn shares(left: List(Key), right: List(Key)) -> Bool {
  list.any(left, fn(key: Key) -> Bool { list.contains(right, key) })
}

fn reaches(env: Env, id: ComponentId, root: ComponentId) -> Bool {
  case id == root {
    True -> True
    False ->
      case dict.get(env.entries, id) {
        Error(_) -> False
        Ok(e) ->
          case e.parent {
            None -> False
            Some(parent) -> reaches(env, parent, root)
          }
      }
  }
}
