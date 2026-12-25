//// Pure environment registry, claims, dependency resolution, and scheduling.

import cane/component
import cane/effect.{type ComponentSchema}
import cane/types.{
  type ComponentId, type EnvError, type EnvState, type Key, type Lifecycle,
  type Namespace, InstantiateFailed, LifecycleActive, LifecycleInactive,
  LifecycleLoading, LifecycleUnloading, Stable, UnknownComponent, UnknownParent,
  Unstable,
}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

type DependencyProviders =
  Dict(Key, ComponentId)

type ScopedKey =
  #(Namespace, Key)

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
    blocked: Option(String),
    pending: Pending,
    committed_view: DependencyProviders,
  )
}

/// `entries` is the component registry by id, including keyless and multi-key
/// components in every lifecycle state. `providers` indexes published
/// `ScopedKey` values to a provider `ComponentId` rather than storing entries:
/// one component may provide several keys or none, a key can be withdrawn
/// while its component still exists, and binding values live in provider
/// actors rather than here.
pub opaque type Env {
  Env(
    state: EnvState,
    entries: Dict(ComponentId, Entry),
    providers: Dict(ScopedKey, ComponentId),
    next_id: ComponentId,
  )
}

pub type Action {
  StartComponent(component.ComponentHandle, DependencyProviders)
  StopComponent(component.ComponentHandle)
  ContinueUnload(component.ComponentHandle)
  ShutdownComponent(ComponentId, component.ComponentHandle)
}

pub fn new() {
  Env(state: Stable, entries: dict.new(), providers: dict.new(), next_id: 1)
}

pub fn state(env: Env) {
  env.state
}

pub fn next_id(env: Env) {
  env.next_id
}

pub fn validate_parent(env: Env, parent: Option(ComponentId)) {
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

pub fn validate_instantiate_parent(env: Env, parent: ComponentId) {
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

pub fn add_component(
  env: Env,
  parent: Option(ComponentId),
  schema: ComponentSchema,
  handle,
) {
  let id = env.next_id
  let e =
    Entry(
      handle: handle,
      parent: parent,
      schema: schema,
      life: LifecycleInactive,
      retired: False,
      blocked: None,
      pending: PendingNone,
      committed_view: dict.new(),
    )
  let entries = dict.insert(env.entries, id, e)
  let env = Env(..env, state: Unstable, entries: entries, next_id: id + 1)
  #(env, id)
}

pub fn mark_retired(env: Env, id: ComponentId) {
  case dict.has_key(env.entries, id) {
    True -> Ok(retire_subtree(env, id))
    False -> Error(UnknownComponent(id))
  }
}

pub fn retire_subtree(env: Env, root: ComponentId) {
  let targets =
    dict.to_list(env.entries)
    |> list.filter(fn(pair) { reaches(env, pair.0, root) })
    |> list.map(fn(pair) { pair.0 })
  mark_retired_ids(env, targets)
}

fn retire_descendants(env: Env, root: ComponentId) {
  let targets =
    dict.to_list(env.entries)
    |> list.filter(fn(pair) { pair.0 != root && reaches(env, pair.0, root) })
    |> list.map(fn(pair) { pair.0 })
  mark_retired_ids(env, targets)
}

fn mark_retired_ids(env: Env, ids: List(ComponentId)) {
  case ids {
    [] -> env
    _ -> {
      let entries =
        list.fold(ids, env.entries, fn(entries, id) {
          case dict.get(entries, id) {
            Error(_) -> entries
            Ok(e) -> dict.insert(entries, id, Entry(..e, retired: True))
          }
        })
      Env(..env, state: Unstable, entries: entries)
    }
  }
}

pub fn handle(env: Env, id: ComponentId) {
  case dict.get(env.entries, id) {
    Ok(e) -> Ok(e.handle)
    Error(_) -> Error(UnknownComponent(id))
  }
}

pub fn loading_ack(env: Env, id: ComponentId) {
  change(env, id, fn(e) {
    case e.pending {
      PendingLoad -> Entry(..e, pending: PendingNone)
      _ -> e
    }
  })
}

pub fn activate(env: Env, id: ComponentId, keys: List(Key)) {
  case dict.get(env.entries, id) {
    Error(_) -> env
    Ok(e) -> {
      let namespace = e.schema.namespace
      let add = fn(acc, key) { dict.insert(acc, #(namespace, key), id) }
      let providers = list.fold(keys, env.providers, add)
      change(Env(..env, providers: providers), id, fn(e) {
        let pending = case e.pending {
          PendingLoad -> PendingNone
          _ -> e.pending
        }
        Entry(..e, life: LifecycleActive, pending: pending)
      })
    }
  }
}

pub fn enter_unloading(env: Env, id: ComponentId, blocked) {
  let env =
    change(env, id, fn(e) {
      let mark = case blocked {
        False -> e.blocked
        True ->
          case resolve_view(env, e.schema.namespace, e.schema.deps) {
            Ok(view) -> Some(fingerprint(view))
            Error(_) -> e.blocked
          }
      }
      let e = Entry(..e, life: LifecycleUnloading, blocked: mark)
      Entry(..e, pending: PendingNone)
    })
  let keep = fn(_, owner) { owner != id }
  Env(..env, providers: dict.filter(env.providers, keep))
}

pub fn component_crashed(env: Env, id: ComponentId) -> Result(Env, Nil) {
  case dict.get(env.entries, id) {
    Error(_) -> Error(Nil)
    Ok(_) -> {
      let keep = fn(_, owner) { owner != id }
      let env =
        Env(
          ..env,
          state: Unstable,
          entries: dict.delete(env.entries, id),
          providers: dict.filter(env.providers, keep),
        )
      Ok(retire_subtree(env, id))
    }
  }
}

pub fn became_inactive(env: Env, id: ComponentId) {
  env
  |> change(id, fn(e) {
    Entry(
      ..e,
      life: LifecycleInactive,
      pending: PendingNone,
      committed_view: dict.new(),
    )
  })
  |> retire_descendants(id)
}

pub fn target_view(
  env: Env,
  id: ComponentId,
) -> Result(DependencyProviders, Nil) {
  case dict.get(env.entries, id) {
    Error(_) -> Error(Nil)
    Ok(e) -> resolve_view(env, e.schema.namespace, e.schema.deps)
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
  case dict.get(env.providers, #(namespace, key)) {
    Error(_) -> False
    Ok(pid) ->
      pid == provider
      && case dict.get(env.entries, provider) {
        Ok(Entry(life: LifecycleActive, retired: False, ..)) -> True
        _ -> False
      }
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

pub fn plan(env: Env) {
  let #(env, stops) = drop_retired(env)
  let ids = dict.keys(env.entries) |> list.sort(int.compare)
  let #(env, actions) =
    list.fold(ids, #(env, []), fn(acc, id) {
      let #(env, actions) = acc
      case dict.get(env.entries, id) {
        Error(_) -> acc
        Ok(e) ->
          case decide(env, id, e) {
            #(env, None) -> #(env, actions)
            #(env, Some(a)) -> #(env, [a, ..actions])
          }
      }
    })
  #(env, list.append(stops, list.reverse(actions)))
}

pub fn is_quiescent(env: Env) {
  env.entries
  |> dict.values
  |> list.all(fn(e) {
    case e.pending, e.retired, e.life {
      PendingNone, False, LifecycleActive -> True
      PendingNone, False, LifecycleInactive -> True
      _, _, _ -> False
    }
  })
}

pub fn quiesce(env: Env) {
  Env(..env, state: Stable)
}

fn fingerprint(view: DependencyProviders) {
  view
  |> dict.to_list
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(e) { e.0 <> "=" <> int.to_string(e.1) })
  |> string.join(",")
}

fn drop_retired(env: Env) {
  dict.to_list(env.entries)
  |> list.fold(#(env, []), fn(acc, pair) {
    let #(id, e) = pair
    case e.retired, e.life {
      True, LifecycleInactive -> {
        let #(next, stops) = acc
        let next = Env(..next, entries: dict.delete(next.entries, id))
        #(next, [ShutdownComponent(id, e.handle), ..stops])
      }
      _, _ -> acc
    }
  })
}

fn decide(env: Env, id: ComponentId, e: Entry) {
  case e.pending, e.life {
    PendingNone, LifecycleInactive ->
      case resolve_view(env, e.schema.namespace, e.schema.deps) {
        Error(_) -> #(env, None)
        Ok(view) -> start_inactive(env, id, e, view)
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

fn start_inactive(env: Env, id: ComponentId, e: Entry, view) {
  let blocked = e.blocked == Some(fingerprint(view))
  let free = claims_clear(env, id, e.schema.namespace, e.schema.provides)
  case blocked || !free {
    True -> #(env, None)
    False -> {
      let e =
        Entry(
          ..e,
          life: LifecycleLoading,
          blocked: None,
          pending: PendingLoad,
          committed_view: view,
        )
      #(put(env, id, e), Some(StartComponent(e.handle, view)))
    }
  }
}

fn live(env: Env, id: ComponentId, e: Entry) {
  let dead =
    e.retired
    || case resolve_view(env, e.schema.namespace, e.schema.deps) {
      Error(_) -> True
      Ok(view) -> view != e.committed_view
    }
  case dead {
    False -> #(env, None)
    True -> {
      let e = Entry(..e, pending: PendingStop)
      #(put(env, id, e), Some(StopComponent(e.handle)))
    }
  }
}

fn put(env: Env, id: ComponentId, e: Entry) {
  Env(..env, entries: dict.insert(env.entries, id, e))
}

fn change(env: Env, id: ComponentId, update: fn(Entry) -> Entry) {
  case dict.get(env.entries, id) {
    Error(_) -> env
    Ok(e) -> put(env, id, update(e))
  }
}

fn resolve_view(env: Env, namespace: Namespace, deps: List(Key)) {
  list.try_fold(deps, dict.new(), fn(acc, key) {
    case dict.get(env.providers, #(namespace, key)) {
      Error(_) -> Error(Nil)
      Ok(pid) ->
        case dict.get(env.entries, pid) {
          Ok(Entry(life: LifecycleActive, retired: False, ..)) ->
            Ok(dict.insert(acc, key, pid))
          _ -> Error(Nil)
        }
    }
  })
}

fn claims_clear(
  env: Env,
  id: ComponentId,
  namespace: Namespace,
  provides: List(Key),
) {
  env.entries
  |> dict.to_list
  |> list.all(fn(pair) {
    let #(other_id, other) = pair
    other_id == id
    || !claiming(other.life)
    || other.schema.namespace != namespace
    || !shares(other.schema.provides, provides)
  })
}

fn claiming(life: Lifecycle) {
  life == LifecycleLoading || life == LifecycleActive
}

fn has_dependents(
  env: Env,
  id: ComponentId,
  namespace: Namespace,
  provides: List(Key),
) {
  env.entries
  |> dict.to_list
  |> list.any(fn(pair) {
    let #(other_id, other) = pair
    other_id != id
    && other.life != LifecycleInactive
    && other.schema.namespace == namespace
    && shares(other.schema.deps, provides)
  })
}

fn shares(left: List(Key), right: List(Key)) {
  list.any(left, fn(key) { list.contains(right, key) })
}

fn reaches(env: Env, id: ComponentId, root: ComponentId) {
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
