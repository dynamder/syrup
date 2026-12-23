import cane/action.{
  type Action, ExposeService, Reject, RunUndo, StopComponent, UnexposeService,
}
import cane/bindings
import cane/context.{type Context}
import cane/derivation
import cane/equiv
import cane/instance.{
  type Instance, type Lifecycle, Active, Child, Inactive, Reloading, Root,
  Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/service_key.{type ServiceKey}
import cane/state.{type State}
import cane/table.{type Resolution, type Table, sorted_keys}
import cane/undo.{type Undo}
import cane/update
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type ActionModelError {
  ModelOutOfSync
  RejectWithExtraActions
  RejectChangedVisibility
  ExposeNotActive(InstanceName, ServiceKey)
  ExposeWhileActive(InstanceName, ServiceKey)
  ExposeKeyUnbound(InstanceName, ServiceKey)
  ExposeDuplicate(InstanceName, ServiceKey)
  ExposeItemsMismatch(InstanceName)
  UnexposeNotActive(InstanceName, ServiceKey)
  UnexposeKeyUnbound(InstanceName, ServiceKey)
  UnexposeNotVisible(InstanceName, ServiceKey)
  UnexposeItemsMismatch(InstanceName)
  VisibilityMismatch
  UnexpectedUnload(InstanceName)
  UnloadWhileInactive(InstanceName)
  UnloadWhileReliedOn(InstanceName, InstanceName)
  UnloadWithoutStop(InstanceName)
  UndoAfterStop(InstanceName)
  DuplicateStop(InstanceName)
  UndoStackMismatch(InstanceName)
  UnloadWhileUnsettled(InstanceName)
}

pub fn action_model_error_to_string(error: ActionModelError) -> String {
  case error {
    ModelOutOfSync -> "action model out of sync with state"
    RejectWithExtraActions -> "Reject must be the only action"
    RejectChangedVisibility -> "Reject changed visible keys/active/stacks"
    ExposeNotActive(name, key) ->
      "ExposeService("
      <> service_key.to_string(key)
      <> ", "
      <> instance_name.to_string(name)
      <> ") while provider is not Active"
    ExposeWhileActive(name, key) ->
      "ExposeService("
      <> service_key.to_string(key)
      <> ", "
      <> instance_name.to_string(name)
      <> ") while provider is already Active"
    ExposeKeyUnbound(name, key) ->
      "ExposeService key "
      <> service_key.to_string(key)
      <> " not bound in "
      <> instance_name.to_string(name)
    ExposeDuplicate(name, key) ->
      "ExposeService duplicate key "
      <> service_key.to_string(key)
      <> " for "
      <> instance_name.to_string(name)
    ExposeItemsMismatch(name) ->
      "ExposeService list mismatch for " <> instance_name.to_string(name)
    UnexposeNotActive(name, key) ->
      "UnexposeService("
      <> service_key.to_string(key)
      <> ", "
      <> instance_name.to_string(name)
      <> ") while provider was not Active"
    UnexposeKeyUnbound(name, key) ->
      "UnexposeService key "
      <> service_key.to_string(key)
      <> " not bound in "
      <> instance_name.to_string(name)
    UnexposeNotVisible(name, key) ->
      "UnexposeService key "
      <> service_key.to_string(key)
      <> " not visible for "
      <> instance_name.to_string(name)
    UnexposeItemsMismatch(name) ->
      "UnexposeService list mismatch for " <> instance_name.to_string(name)
    VisibilityMismatch -> "visible key set does not match state"
    UnexpectedUnload(name) ->
      "unexpected RunUndo/StopComponent for " <> instance_name.to_string(name)
    UnloadWhileInactive(name) ->
      "unload action while instance is not installed: "
      <> instance_name.to_string(name)
    UnloadWhileReliedOn(name, reliant) ->
      "unload of "
      <> instance_name.to_string(name)
      <> " while relied on by "
      <> instance_name.to_string(reliant)
    UnloadWithoutStop(name) ->
      "unload actions without StopComponent for "
      <> instance_name.to_string(name)
    UndoAfterStop(name) ->
      "RunUndo after StopComponent for " <> instance_name.to_string(name)
    DuplicateStop(name) ->
      "duplicate StopComponent for " <> instance_name.to_string(name)
    UndoStackMismatch(name) ->
      "RunUndo stack mismatch for " <> instance_name.to_string(name)
    UnloadWhileUnsettled(name) ->
      "unload of "
      <> instance_name.to_string(name)
      <> " did not end Inactive or Active"
  }
}

fn sorted_instance_entries(state: State) -> List(#(InstanceName, Instance)) {
  state.instances
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
  })
}

fn sorted_instance_names(state: State) -> List(InstanceName) {
  sorted_instance_entries(state)
  |> list.map(fn(entry) { entry.0 })
}

fn instance_at(state: State, name: InstanceName) -> Option(Instance) {
  case dict.get(state.instances, name) {
    Ok(instance) -> Some(instance)
    Error(Nil) -> None
  }
}

fn has_name(names: List(InstanceName), name: InstanceName) -> Bool {
  list.any(names, fn(candidate) { candidate == name })
}

fn has_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
}

fn dedup_names(names: List(InstanceName)) -> List(InstanceName) {
  case names {
    [] -> []
    [first, ..rest] -> [
      first,
      ..dedup_names(list.filter(rest, fn(name) { name != first }))
    ]
  }
}

fn sort_and_dedup_names(names: List(InstanceName)) -> List(InstanceName) {
  names
  |> list.sort(fn(left, right) {
    string.compare(
      instance_name.to_string(left),
      instance_name.to_string(right),
    )
  })
  |> dedup_names
}

fn union_names(a: State, b: State) -> List(InstanceName) {
  sort_and_dedup_names(list.append(
    sorted_instance_names(a),
    sorted_instance_names(b),
  ))
}

fn lifecycle_omega(lifecycle: Lifecycle) -> Option(Resolution) {
  case lifecycle {
    Reloading(_, _, resolution) -> Some(resolution)
    Active(_, resolution) -> Some(resolution)
    Unloading(_, resolution) -> Some(resolution)
    Inactive -> None
  }
}

fn context_resolution(lifecycle: Lifecycle) -> Resolution {
  case lifecycle_omega(lifecycle) {
    Some(resolution) -> resolution
    None -> dict.new()
  }
}

fn active_names(state: State) -> List(InstanceName) {
  sorted_instance_names(state)
  |> list.filter(fn(name) {
    case instance_at(state, name) {
      Some(instance) ->
        case instance.state {
          Active(_, _) -> True
          _ -> False
        }
      None -> False
    }
  })
}

fn visible_of(state: State) -> Dict(ServiceKey, InstanceName) {
  list.fold(sorted_instance_entries(state), dict.new(), fn(acc, entry) {
    let name = entry.0
    case entry.1.state {
      Active(_, _) ->
        dict.fold(bindings.table(entry.1.bindings), acc, fn(table_acc, key, _) {
          dict.insert(table_acc, key, name)
        })
      _ -> acc
    }
  })
}

fn stacks_of(state: State) -> Dict(InstanceName, List(Undo)) {
  list.fold(sorted_instance_entries(state), dict.new(), fn(acc, entry) {
    case entry.1.state {
      Reloading(_, stack, _) -> dict.insert(acc, entry.0, stack)
      Active(stack, _) -> dict.insert(acc, entry.0, stack)
      Unloading(stack, _) -> dict.insert(acc, entry.0, stack)
      Inactive -> acc
    }
  })
}

/// 实现层动作观察模型：跟踪每名字 undo 栈、可见键与 Active 集合。
/// 用 `action_model_from_state` 或 `model_ctx_new` 与起始状态对齐。
pub type ActionModel {
  ActionModel(
    active: List(InstanceName),
    visible: Dict(ServiceKey, InstanceName),
    stacks: Dict(InstanceName, List(Undo)),
  )
}

pub fn empty_action_model() -> ActionModel {
  ActionModel(active: [], visible: dict.new(), stacks: dict.new())
}

pub fn action_model_from_state(state: State) -> ActionModel {
  ActionModel(
    active: active_names(state),
    visible: visible_of(state),
    stacks: stacks_of(state),
  )
}

fn model_matches(model: ActionModel, state: State) -> Bool {
  model.active == active_names(state)
  && model.visible == visible_of(state)
  && model.stacks == stacks_of(state)
}

fn action_is_reject(action: Action) -> Bool {
  case action {
    Reject(_) -> True
    _ -> False
  }
}

type ActionWalk {
  ActionWalk(
    visible: Dict(ServiceKey, InstanceName),
    undo_groups: Dict(InstanceName, List(Undo)),
    stops: List(InstanceName),
  )
}

fn append_undo_group(
  groups: Dict(InstanceName, List(Undo)),
  name: InstanceName,
  undo: Undo,
) -> Dict(InstanceName, List(Undo)) {
  let existing = case dict.get(groups, name) {
    Ok(undos) -> undos
    Error(Nil) -> []
  }
  dict.insert(groups, name, list.append(existing, [undo]))
}

fn walk_action(
  walk: ActionWalk,
  action: Action,
  old_state: State,
  new_state: State,
) -> Result(ActionWalk, ActionModelError) {
  case action {
    ExposeService(key, provider) ->
      case instance_at(new_state, provider) {
        None -> Error(ExposeNotActive(provider, key))
        Some(new_instance) ->
          case new_instance.state {
            Active(_, _) ->
              case dict.has_key(bindings.table(new_instance.bindings), key) {
                False -> Error(ExposeKeyUnbound(provider, key))
                True ->
                  case dict.has_key(walk.visible, key) {
                    True -> Error(ExposeDuplicate(provider, key))
                    False -> {
                      let old_already_active = case
                        instance_at(old_state, provider)
                      {
                        Some(old_check) ->
                          case old_check.state {
                            Active(_, _) -> True
                            _ -> False
                          }
                        None -> False
                      }
                      case
                        old_already_active && !has_name(walk.stops, provider)
                      {
                        True -> Error(ExposeWhileActive(provider, key))
                        False ->
                          Ok(
                            ActionWalk(
                              ..walk,
                              visible: dict.insert(walk.visible, key, provider),
                            ),
                          )
                      }
                    }
                  }
              }
            _ -> Error(ExposeNotActive(provider, key))
          }
      }
    UnexposeService(key, provider) ->
      case instance_at(old_state, provider) {
        None -> Error(UnexposeNotActive(provider, key))
        Some(old_instance) ->
          case old_instance.state {
            Active(_, _) ->
              case dict.has_key(bindings.table(old_instance.bindings), key) {
                False -> Error(UnexposeKeyUnbound(provider, key))
                True ->
                  case dict.get(walk.visible, key) {
                    Ok(visible_provider) ->
                      case visible_provider == provider {
                        True ->
                          Ok(
                            ActionWalk(
                              ..walk,
                              visible: dict.delete(walk.visible, key),
                            ),
                          )
                        False -> Error(UnexposeNotVisible(provider, key))
                      }
                    Error(Nil) -> Error(UnexposeNotVisible(provider, key))
                  }
              }
            _ -> Error(UnexposeNotActive(provider, key))
          }
      }
    RunUndo(name, undo) ->
      case has_name(walk.stops, name) {
        True -> Error(UndoAfterStop(name))
        False ->
          Ok(
            ActionWalk(
              ..walk,
              undo_groups: append_undo_group(walk.undo_groups, name, undo),
            ),
          )
      }
    StopComponent(name) ->
      case has_name(walk.stops, name) {
        True -> Error(DuplicateStop(name))
        False -> Ok(ActionWalk(..walk, stops: list.append(walk.stops, [name])))
      }
    Reject(_) -> Error(RejectWithExtraActions)
  }
}

fn walk_actions(
  walk: ActionWalk,
  actions: List(Action),
  old_state: State,
  new_state: State,
) -> Result(ActionWalk, ActionModelError) {
  case actions {
    [] -> Ok(walk)
    [action, ..rest] ->
      case walk_action(walk, action, old_state, new_state) {
        Error(error) -> Error(error)
        Ok(next) -> walk_actions(next, rest, old_state, new_state)
      }
  }
}

fn must_unload(
  old_lifecycle: Lifecycle,
  new_lifecycle: Option(Lifecycle),
) -> Bool {
  case old_lifecycle {
    Inactive -> False
    Active(_, _) ->
      case new_lifecycle {
        Some(Inactive) -> True
        None -> True
        Some(Active(_, _)) -> False
        Some(Reloading(_, _, _)) -> False
        Some(Unloading(_, _)) -> False
      }
    Reloading(_, _, _) ->
      case new_lifecycle {
        Some(Inactive) -> True
        None -> True
        _ -> False
      }
    Unloading(_, _) ->
      case new_lifecycle {
        Some(Unloading(_, _)) -> False
        _ -> True
      }
  }
}

fn lifecycle_option(instance: Option(Instance)) -> Option(Lifecycle) {
  case instance {
    None -> None
    Some(inner) -> Some(inner.state)
  }
}

fn reliant_names(state: State, name: InstanceName) -> List(InstanceName) {
  sorted_instance_entries(state)
  |> list.filter_map(fn(entry) {
    let other_name = entry.0
    let other = entry.1
    case other_name != name && derivation.is_installed(other) {
      False -> Error(Nil)
      True ->
        case lifecycle_omega(other.state) {
          None -> Error(Nil)
          Some(omega) ->
            case
              list.any(other.deps, fn(key) {
                case dict.get(omega, key) {
                  Ok(provider) -> provider == name
                  Error(Nil) -> False
                }
              })
            {
              True -> Ok(other_name)
              False -> Error(Nil)
            }
        }
    }
  })
}

fn starts_with(items: List(a), prefix: List(a)) -> Bool {
  case prefix {
    [] -> True
    [first, ..rest] ->
      case items {
        [] -> False
        [item, ..item_rest] ->
          case item == first {
            True -> starts_with(item_rest, rest)
            False -> False
          }
      }
  }
}

fn ends_with(items: List(a), suffix: List(a)) -> Bool {
  starts_with(list.reverse(items), list.reverse(suffix))
}

fn find_action_index(
  actions: List(Action),
  index: Int,
  matches: fn(Action) -> Bool,
) -> Option(Int) {
  case actions {
    [] -> None
    [action, ..rest] ->
      case matches(action) {
        True -> Some(index)
        False -> find_action_index(rest, index + 1, matches)
      }
  }
}

fn first_unload_index(
  actions: List(Action),
  name: InstanceName,
) -> Option(Int) {
  find_action_index(actions, 0, fn(action) {
    case action {
      RunUndo(target, _) -> target == name
      StopComponent(target) -> target == name
      _ -> False
    }
  })
}

fn stop_index(actions: List(Action), name: InstanceName) -> Option(Int) {
  find_action_index(actions, 0, fn(action) {
    case action {
      StopComponent(target) -> target == name
      _ -> False
    }
  })
}

fn expose_keys_for(
  actions: List(Action),
  name: InstanceName,
) -> List(ServiceKey) {
  list.filter_map(actions, fn(action) {
    case action {
      ExposeService(key, provider) ->
        case provider == name {
          True -> Ok(key)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn unexpose_keys_for(
  actions: List(Action),
  name: InstanceName,
) -> List(ServiceKey) {
  list.filter_map(actions, fn(action) {
    case action {
      UnexposeService(key, provider) ->
        case provider == name {
          True -> Ok(key)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn check_reliants(
  reliants: List(InstanceName),
  actions: List(Action),
  name: InstanceName,
  first_index: Int,
) -> Result(Nil, ActionModelError) {
  case reliants {
    [] -> Ok(Nil)
    [reliant, ..rest] ->
      case stop_index(actions, reliant) {
        Some(stop_at) ->
          case stop_at < first_index {
            True -> check_reliants(rest, actions, name, first_index)
            False -> Error(UnloadWhileReliedOn(name, reliant))
          }
        None -> Error(UnloadWhileReliedOn(name, reliant))
      }
  }
}

fn check_stack(
  name: InstanceName,
  old_lifecycle: Lifecycle,
  undo_list: List(Undo),
) -> Result(Nil, ActionModelError) {
  case old_lifecycle {
    Active(stack, _) ->
      case undo_list == stack {
        True -> Ok(Nil)
        False -> Error(UndoStackMismatch(name))
      }
    Unloading(stack, _) ->
      case undo_list == stack {
        True -> Ok(Nil)
        False -> Error(UndoStackMismatch(name))
      }
    Reloading(_, stack, _) ->
      case ends_with(undo_list, stack) {
        True -> Ok(Nil)
        False -> Error(UndoStackMismatch(name))
      }
    Inactive -> Error(UnloadWhileInactive(name))
  }
}

fn validate_unload(
  name: InstanceName,
  old_instance: Instance,
  new_lifecycle: Option(Lifecycle),
  undo_list: List(Undo),
  actions: List(Action),
  old_state: State,
) -> Result(Nil, ActionModelError) {
  let settled_after = case new_lifecycle {
    Some(Inactive) -> True
    Some(Active(_, _)) -> True
    _ -> False
  }
  case settled_after {
    False -> Error(UnloadWhileUnsettled(name))
    True ->
      case first_unload_index(actions, name) {
        None -> Error(UnloadWithoutStop(name))
        Some(first_index) ->
          case
            check_reliants(
              reliant_names(old_state, name),
              actions,
              name,
              first_index,
            )
          {
            Error(error) -> Error(error)
            Ok(Nil) -> check_stack(name, old_instance.state, undo_list)
          }
      }
  }
}

fn validate_names(
  names: List(InstanceName),
  walk: ActionWalk,
  old_state: State,
  new_state: State,
  actions: List(Action),
) -> Result(Nil, ActionModelError) {
  case names {
    [] -> Ok(Nil)
    [name, ..rest] -> {
      let old_instance = instance_at(old_state, name)
      let new_instance = instance_at(new_state, name)
      let has_group = has_name(walk.stops, name)
      let has_undos = dict.has_key(walk.undo_groups, name)
      let new_lifecycle = lifecycle_option(new_instance)
      let required = case old_instance {
        Some(instance) -> must_unload(instance.state, new_lifecycle)
        None -> False
      }
      let undos = case dict.get(walk.undo_groups, name) {
        Ok(stack) -> stack
        Error(Nil) -> []
      }
      let unload_check = case old_instance {
        None ->
          case has_group || has_undos {
            True -> Error(UnloadWhileInactive(name))
            False -> Ok(Nil)
          }
        Some(instance) ->
          case has_undos && !has_group {
            True -> Error(UnloadWithoutStop(name))
            False ->
              case has_group {
                True ->
                  case required {
                    False -> Error(UnexpectedUnload(name))
                    True ->
                      validate_unload(
                        name,
                        instance,
                        new_lifecycle,
                        undos,
                        actions,
                        old_state,
                      )
                  }
                False ->
                  case required {
                    True -> Error(UnloadWithoutStop(name))
                    False -> Ok(Nil)
                  }
              }
          }
      }
      case unload_check {
        Error(error) -> Error(error)
        Ok(Nil) -> {
          let old_active = case old_instance {
            Some(instance) ->
              case instance.state {
                Active(_, _) -> True
                _ -> False
              }
            None -> False
          }
          let new_active = case new_instance {
            Some(instance) ->
              case instance.state {
                Active(_, _) -> True
                _ -> False
              }
            None -> False
          }
          let enters_active =
            new_active
            && case old_active && !has_group {
              True -> False
              False -> True
            }
          let expose_expected = case enters_active, new_instance {
            True, Some(instance) ->
              sorted_keys(bindings.table(instance.bindings))
            _, _ -> []
          }
          let actual_exposes = expose_keys_for(actions, name)
          let leaves_active =
            old_active
            && case !new_active {
              True -> True
              False -> has_group
            }
          let unexpose_expected = case leaves_active, old_instance {
            True, Some(instance) ->
              sorted_keys(bindings.table(instance.bindings))
            _, _ -> []
          }
          let actual_unexposes = unexpose_keys_for(actions, name)
          case actual_exposes == expose_expected {
            False -> Error(ExposeItemsMismatch(name))
            True ->
              case actual_unexposes == unexpose_expected {
                False -> Error(UnexposeItemsMismatch(name))
                True ->
                  validate_names(rest, walk, old_state, new_state, actions)
              }
          }
        }
      }
    }
  }
}

/// 检查一步的 Action 轨迹是否满足实现层断言；纯读两个状态并返回更新后的模型。
/// 模型保存每名字 undo 栈、可见键与 Active 集合，先校验与 old_state 一致。
pub fn action_model_check(
  model: ActionModel,
  old_state: State,
  new_state: State,
  actions: List(Action),
) -> Result(ActionModel, ActionModelError) {
  case model_matches(model, old_state) {
    False -> Error(ModelOutOfSync)
    True ->
      case list.any(actions, action_is_reject) {
        True ->
          case actions {
            [Reject(_)] ->
              case
                active_names(old_state) == active_names(new_state)
                && visible_of(old_state) == visible_of(new_state)
                && stacks_of(old_state) == stacks_of(new_state)
              {
                False -> Error(RejectChangedVisibility)
                True ->
                  Ok(ActionModel(
                    active: active_names(new_state),
                    visible: visible_of(new_state),
                    stacks: stacks_of(new_state),
                  ))
              }
            _ -> Error(RejectWithExtraActions)
          }
        False -> {
          let walk =
            ActionWalk(
              visible: visible_of(old_state),
              undo_groups: dict.new(),
              stops: [],
            )
          case walk_actions(walk, actions, old_state, new_state) {
            Error(error) -> Error(error)
            Ok(final_walk) -> {
              let new_visible = visible_of(new_state)
              case final_walk.visible == new_visible {
                False -> Error(VisibilityMismatch)
                True -> {
                  let action_names =
                    list.append(
                      final_walk.stops,
                      dict.keys(final_walk.undo_groups),
                    )
                  case
                    validate_names(
                      sort_and_dedup_names(list.append(
                        union_names(old_state, new_state),
                        action_names,
                      )),
                      final_walk,
                      old_state,
                      new_state,
                      actions,
                    )
                  {
                    Error(error) -> Error(error)
                    Ok(Nil) ->
                      Ok(ActionModel(
                        active: active_names(new_state),
                        visible: new_visible,
                        stacks: stacks_of(new_state),
                      ))
                  }
                }
              }
            }
          }
        }
      }
  }
}

/// Def 74（p51）支持集 A：n ∈ A ≔ ¬τ_n ∧ (π_n = root ∨ π_n ∈ A) ∧ ∀k∈d_n. ∃m∈A. k∈p_m。
/// 只读 τ、π、d、p（不读生命周期/ω）；按名字升序；取最小不动点。
pub fn support_set(state: State) -> List(InstanceName) {
  let candidates = sorted_instance_names(state)
  grow_support(state, candidates, [])
}

fn grow_support(
  state: State,
  candidates: List(InstanceName),
  current: List(InstanceName),
) -> List(InstanceName) {
  let next =
    list.filter(candidates, fn(name) {
      case instance_at(state, name) {
        Some(instance) -> is_supported(state, instance, current)
        None -> False
      }
    })
  case next == current {
    True -> current
    False -> grow_support(state, candidates, next)
  }
}

fn is_supported(
  state: State,
  instance: Instance,
  supported: List(InstanceName),
) -> Bool {
  case instance.retired {
    True -> False
    False -> {
      let parent_supported = case instance.parent {
        Root -> True
        Child(parent) -> has_name(supported, parent)
      }
      parent_supported
      && list.all(instance.deps, fn(key) {
        list.any(supported, fn(provider_name) {
          case instance_at(state, provider_name) {
            Some(provider) -> has_key(provider.provides, key)
            None -> False
          }
        })
      })
    }
  }
}

pub type Episode {
  Episode(name: InstanceName, begin_step: Int, end_step: Option(Int))
}

pub type StepObservation {
  StepObservation(
    step: Int,
    name: InstanceName,
    target: Option(Resolution),
    omega: Option(Resolution),
  )
}

/// 记录 episode 边界与每步的 target/ω；step 为 1 起始的步号，观察的是该步结果状态。
/// 只存纯数据投影，不保存 State。
pub type EpisodeTracker {
  EpisodeTracker(
    step: Int,
    episodes: List(Episode),
    observations: List(StepObservation),
  )
}

pub fn episode_tracker_new() -> EpisodeTracker {
  EpisodeTracker(step: 0, episodes: [], observations: [])
}

fn installed_at(state: State, name: InstanceName) -> Bool {
  case instance_at(state, name) {
    Some(instance) -> derivation.is_installed(instance)
    None -> False
  }
}

fn observe_state(step: Int, state: State) -> List(StepObservation) {
  list.map(sorted_instance_entries(state), fn(entry) {
    let name = entry.0
    let instance = entry.1
    let target = case derivation.expected_resolution(state, name) {
      Ok(resolution) -> resolution
      Error(_) -> None
    }
    StepObservation(
      step: step,
      name: name,
      target: target,
      omega: lifecycle_omega(instance.state),
    )
  })
}

pub fn episode_tracker_from_state(state: State) -> EpisodeTracker {
  let episodes =
    list.filter_map(sorted_instance_names(state), fn(name) {
      case installed_at(state, name) {
        True -> Ok(Episode(name: name, begin_step: 0, end_step: None))
        False -> Error(Nil)
      }
    })
  EpisodeTracker(
    step: 0,
    episodes: episodes,
    observations: observe_state(0, state),
  )
}

fn close_episode(
  episodes: List(Episode),
  name: InstanceName,
  step: Int,
) -> List(Episode) {
  case episodes {
    [] -> []
    [episode, ..rest] ->
      case episode.name == name && episode.end_step == None {
        True -> [Episode(..episode, end_step: Some(step)), ..rest]
        False -> [episode, ..close_episode(rest, name, step)]
      }
  }
}

fn track_step_episodes(
  episodes: List(Episode),
  names: List(InstanceName),
  old_state: State,
  new_state: State,
  step: Int,
) -> List(Episode) {
  list.fold(names, episodes, fn(acc, name) {
    let old_installed = installed_at(old_state, name)
    let new_installed = installed_at(new_state, name)
    case old_installed, new_installed {
      False, True ->
        list.append(acc, [Episode(name: name, begin_step: step, end_step: None)])
      True, False -> close_episode(acc, name, step)
      _, _ -> acc
    }
  })
}

pub fn episode_tracker_record(
  tracker: EpisodeTracker,
  old_state: State,
  new_state: State,
) -> EpisodeTracker {
  let next_step = tracker.step + 1
  EpisodeTracker(
    step: next_step,
    episodes: track_step_episodes(
      tracker.episodes,
      union_names(old_state, new_state),
      old_state,
      new_state,
      next_step,
    ),
    observations: list.append(
      tracker.observations,
      observe_state(next_step, new_state),
    ),
  )
}

pub fn episode_tracker_step(tracker: EpisodeTracker) -> Int {
  tracker.step
}

pub fn episode_tracker_episodes(tracker: EpisodeTracker) -> List(Episode) {
  tracker.episodes
}

pub fn episode_tracker_observations(
  tracker: EpisodeTracker,
) -> List(StepObservation) {
  tracker.observations
}

pub fn episodes_of(
  tracker: EpisodeTracker,
  name: InstanceName,
) -> List(Episode) {
  list.filter(tracker.episodes, fn(episode) { episode.name == name })
}

pub fn observations_of(
  tracker: EpisodeTracker,
  name: InstanceName,
) -> List(StepObservation) {
  list.filter(tracker.observations, fn(observation) { observation.name == name })
}

pub type ReplayEntry {
  ReplayEntry(step: Int, target: InstanceName, update: update.Update)
}

/// 记录被接受的 Yield.update 完整表与作用对象；`replay_tables` 按序以
/// `update.table` 覆盖目标实例的表，供 Thm 68 / Cor 69 重放比较。
pub type RefReplay {
  RefReplay(entries: List(ReplayEntry))
}

pub fn replay_new() -> RefReplay {
  RefReplay(entries: [])
}

pub fn replay_record(
  replay: RefReplay,
  step: Int,
  target: InstanceName,
  recorded_update: update.Update,
) -> RefReplay {
  case replay {
    RefReplay(entries) ->
      RefReplay(
        entries: list.append(entries, [
          ReplayEntry(step: step, target: target, update: recorded_update),
        ]),
      )
  }
}

pub fn replay_entries(replay: RefReplay) -> List(ReplayEntry) {
  case replay {
    RefReplay(entries) -> entries
  }
}

pub fn replay_entries_between(
  entries: List(ReplayEntry),
  start: Int,
  end: Int,
) -> List(ReplayEntry) {
  list.filter(entries, fn(entry) { entry.step >= start && entry.step < end })
}

pub fn replay_tables(
  initial: Dict(InstanceName, Table),
  entries: List(ReplayEntry),
) -> Dict(InstanceName, Table) {
  list.fold(entries, initial, fn(acc, entry) {
    dict.insert(acc, entry.target, update.table(entry.update))
  })
}

pub type IteratorObs {
  ObsTruncated
  ObsExhausted
  ObsYield(
    provides: List(ServiceKey),
    table: Table,
    undo: Undo,
    next: IteratorObs,
  )
  ObsRaise(String)
}

/// 有界纯读观察；depth 与 equiv.states_equiv 的 depth 语义一致。
pub fn iterator_obs(
  iterator: Iterator,
  name: InstanceName,
  ctx: Context,
  probe: equiv.Probe,
  depth: Int,
) -> IteratorObs {
  case depth <= 0 {
    True -> ObsTruncated
    False ->
      case probe(iterator.owned_by(iterator, name), ctx) {
        None -> ObsExhausted
        Some(Yield(recorded_update, undo, next)) ->
          ObsYield(
            provides: update.provides(recorded_update),
            table: update.table(recorded_update),
            undo: undo,
            next: iterator_obs(next, name, ctx, probe, depth - 1),
          )
        Some(Raise(reason)) -> ObsRaise(reason)
      }
  }
}

pub type InstanceObs {
  InstanceObs(
    name: InstanceName,
    view: equiv.InstanceView,
    effect: IteratorObs,
    remaining: Option(IteratorObs),
  )
}

pub type StateObs {
  StateObs(view: equiv.StateView, instances: List(InstanceObs))
}

/// 基于 equiv.state_view + iterator_obs 的纯数据观察快照。
pub fn state_obs(state: State, probe: equiv.Probe, depth: Int) -> StateObs {
  let view = equiv.state_view(state)
  StateObs(
    view: view,
    instances: list.map(view.instances, fn(entry) {
      let name = entry.0
      let assert Ok(instance) = dict.get(state.instances, name)
      let assert Ok(ctx) =
        derivation.context_for(state, name, context_resolution(instance.state))
      let remaining = case instance.state {
        Reloading(iterator, _, _) ->
          Some(iterator_obs(iterator, name, ctx, probe, depth))
        _ -> None
      }
      InstanceObs(
        name: name,
        view: entry.1,
        effect: iterator_obs(instance.effect, name, ctx, probe, depth),
        remaining: remaining,
      )
    }),
  )
}

/// `step_checked` 的推进上下文；`model_ctx_new` 必须传入这一串推进的起始状态，
/// ActionModel / EpisodeTracker 以该状态为基线。
pub type ModelCtx {
  ModelCtx(
    action_model: ActionModel,
    episodes: EpisodeTracker,
    replay: RefReplay,
    probe: equiv.Probe,
    depth: Int,
    fuel: Int,
    seed: Option(Int),
    trace: List(String),
  )
}

pub fn model_ctx_new(
  initial_state: State,
  probe: equiv.Probe,
  depth: Int,
  fuel: Int,
  seed: Option(Int),
) -> ModelCtx {
  ModelCtx(
    action_model: action_model_from_state(initial_state),
    episodes: episode_tracker_from_state(initial_state),
    replay: replay_new(),
    probe: probe,
    depth: depth,
    fuel: fuel,
    seed: seed,
    trace: [],
  )
}
