import cane/action
import cane/bindings
import cane/component.{type Component}
import cane/derivation
import cane/instance.{
  type Instance, Active, Child, Inactive, Instance as InstanceCtor, Reloading,
  Root, Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator}
import cane/kernel_error.{type KernelError}
import cane/service_key.{type ServiceKey}
import cane/state.{type State, State as StateCtor, lookup}
import cane/table.{type Resolution, sorted_keys}
import cane/undo.{type Undo, written_keys}
import cane/update.{
  type Update, UndeclaredKey, matches_provides, new as update_new,
  provides as recorded_provides, table as update_table,
}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn sorted_instances(state: State) -> List(#(InstanceName, Instance)) {
  state.instances
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
  })
}

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(a, b) {
    string.compare(service_key.to_string(a), service_key.to_string(b))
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

fn find_provider_conflict(
  state: State,
  provides: List(ServiceKey),
) -> Option(#(ServiceKey, InstanceName)) {
  let sorted_provides = sorted_service_keys(provides)
  case
    list.find(sorted_instances(state), fn(entry) {
      list.any(sorted_provides, fn(key) { contains_key(entry.1.provides, key) })
    })
  {
    Error(Nil) -> None
    Ok(entry) ->
      case
        list.find(sorted_provides, fn(key) {
          contains_key(entry.1.provides, key)
        })
      {
        Ok(key) -> Some(#(key, entry.0))
        Error(Nil) -> None
      }
  }
}

fn put_instance(state: State, name: InstanceName, inst: Instance) -> State {
  StateCtor(
    instances: dict.insert(state.instances, name, inst),
    unowned: state.unowned,
    next_generated: state.next_generated,
  )
}

fn target_equals_omega(
  expected: Option(Resolution),
  omega: Resolution,
) -> Bool {
  case expected {
    Some(target) -> derivation.same_resolution(target, omega)
    None -> False
  }
}

fn first_undeclared_key(
  update: Update,
  provides: List(ServiceKey),
) -> ServiceKey {
  let recorded = recorded_provides(update)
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
  // matches_provides 为假保证 recorded 与 provides 至少一侧有键，候选必非空。
  let assert [first, ..] = candidates
  first
}

fn validate_update(
  update: Update,
  provides: List(ServiceKey),
  name: InstanceName,
) -> Result(Update, KernelError) {
  case matches_provides(update, provides) {
    True -> Ok(update)
    False ->
      Error(kernel_error.UndeclaredKey(
        name,
        UndeclaredKey(key: first_undeclared_key(update, provides)),
      ))
  }
}

fn validate_undo(
  undo: Undo,
  provides: List(ServiceKey),
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case list.find(written_keys(undo), fn(key) { !contains_key(provides, key) }) {
    Ok(key) -> Error(kernel_error.UndeclaredUndoKey(name, key))
    Error(Nil) -> Ok(Nil)
  }
}

/// O-Insert（p34）：建立新的 Inactive 实例，effect 按名字绑定 owner。
pub fn insert(
  state: State,
  name: InstanceName,
  component: Component,
) -> Result(State, KernelError) {
  let deps = component.deps
  let provides = component.provides
  case first_duplicate(deps) {
    Some(key) -> Error(kernel_error.DuplicateKeyInComponent(key))
    None ->
      case first_duplicate(provides) {
        Some(key) -> Error(kernel_error.DuplicateKeyInComponent(key))
        None ->
          case dict.has_key(state.instances, name) {
            True -> Error(kernel_error.DuplicateName(name))
            False ->
              case find_provider_conflict(state, provides) {
                Some(#(key, other)) ->
                  Error(kernel_error.DuplicateProvider(key, other))
                None -> {
                  let inst =
                    InstanceCtor(
                      deps: deps,
                      provides: provides,
                      effect: iterator.owned_by(component.effect, name),
                      parent: Root,
                      bindings: bindings.empty(provides),
                      retired: False,
                      outcome: None,
                      state: Inactive,
                    )
                  Ok(put_instance(state, name, inst))
                }
              }
          }
      }
  }
}

/// O-Insert（p34）的匿名变体：名字取下一编号，成功后计数器只增不减。
pub fn insert_anonymous(
  state: State,
  component: Component,
) -> Result(#(State, InstanceName), KernelError) {
  let name = instance_name.generated(state.next_generated)
  let bumped =
    StateCtor(
      instances: state.instances,
      unowned: state.unowned,
      next_generated: state.next_generated + 1,
    )
  case insert(bumped, name, component) {
    Ok(new_state) -> Ok(#(new_state, name))
    Error(err) -> Error(err)
  }
}

/// O-Retire（p34）：只写 retired，对所有生命周期状态无条件、不级联；幂等。
pub fn retire(state: State, name: InstanceName) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.retired {
        True -> Ok(state)
        False ->
          Ok(put_instance(state, name, InstanceCtor(..inst, retired: True)))
      }
  }
}

fn has_children(state: State, name: InstanceName) -> Bool {
  state.instances
  |> dict.to_list
  |> list.any(fn(entry) {
    case entry.1.parent {
      Child(parent) -> parent == name
      Root -> False
    }
  })
}

/// O-Remove（p34）：需 retired、θ=Inactive、bindings 表为空、无子实例。
pub fn remove(state: State, name: InstanceName) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.retired {
        False -> Error(kernel_error.NotRetired(name))
        True ->
          case inst.state {
            Inactive ->
              case dict.is_empty(bindings.table(inst.bindings)) {
                False -> Error(kernel_error.BindingsNotEmpty(name))
                True ->
                  case has_children(state, name) {
                    True -> Error(kernel_error.RemovingWithChildren(name))
                    False ->
                      Ok(StateCtor(
                        instances: dict.delete(state.instances, name),
                        unowned: state.unowned,
                        next_generated: state.next_generated,
                      ))
                  }
              }
            _ -> Error(kernel_error.NotInactive(name))
          }
      }
  }
}

/// L-Begin（p36）：θ=Inactive 且 error-free、target≠⊥ 时固化 ω 并进入 Reloading。
/// 不发布提供键、无 Action。
pub fn begin(state: State, name: InstanceName) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Inactive ->
          case inst.outcome {
            Some(_) -> Error(kernel_error.Failed(name))
            None ->
              case derivation.expected_resolution(state, name) {
                Error(err) -> Error(kernel_error.UnknownInstance(err))
                Ok(None) -> Error(kernel_error.TargetUnavailable(name))
                Ok(Some(omega)) ->
                  Ok(put_instance(
                    state,
                    name,
                    InstanceCtor(
                      ..inst,
                      state: Reloading(
                        remaining: iterator.owned_by(inst.effect, name),
                        accumulator: [],
                        resolution: omega,
                      ),
                    ),
                  ))
              }
          }
        _ -> Error(kernel_error.NotInactive(name))
      }
  }
}

/// L-Iter（p36）：应用一次 Yield，要求 target=ω；新 undo 前插、remaining 重新绑定
/// owner。update 的 provides 不符时显式拒绝。
pub fn advance(
  state: State,
  name: InstanceName,
  update: Update,
  undo: Undo,
  next: Iterator,
) -> Result(#(State, List(action.Action)), KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Reloading(_, accumulator, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_equals_omega(expected, omega) {
                False -> Error(kernel_error.TargetDrifted(name))
                True ->
                  case validate_update(update, inst.provides, name) {
                    Error(err) -> Error(err)
                    Ok(accepted) ->
                      case validate_undo(undo, inst.provides, name) {
                        Error(err) -> Error(err)
                        Ok(_) ->
                          Ok(
                            #(
                              put_instance(
                                state,
                                name,
                                InstanceCtor(
                                  ..inst,
                                  bindings: bindings.from_update(accepted),
                                  state: Reloading(
                                    remaining: iterator.owned_by(next, name),
                                    accumulator: [undo, ..accumulator],
                                    resolution: omega,
                                  ),
                                ),
                              ),
                              [],
                            ),
                          )
                      }
                  }
              }
          }
        _ -> Error(kernel_error.NotReloading(name))
      }
  }
}

/// L-Finish（p36；本编码的终止步）：θ→Active(g, ω)，不携带 δ；
/// 按 sorted_keys 发出 ExposeService。
pub fn finish(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Reloading(_, accumulator, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_equals_omega(expected, omega) {
                False -> Error(kernel_error.TargetDrifted(name))
                True -> {
                  let actions =
                    bindings.table(inst.bindings)
                    |> sorted_keys
                    |> list.map(fn(key) { action.ExposeService(key, name) })
                  Ok(#(
                    put_instance(
                      state,
                      name,
                      InstanceCtor(
                        ..inst,
                        state: Active(
                          accumulator: accumulator,
                          resolution: omega,
                        ),
                      ),
                    ),
                    actions,
                  ))
                }
              }
          }
        _ -> Error(kernel_error.NotReloading(name))
      }
  }
}

/// L-Divert landing（p37）：target≠ω 时从 Reloading 转 Unloading；
/// landed 为 Some 时应用该步 update/undo，None 时恒等。不执行逆操作、不清栈。
pub fn divert(
  state: State,
  name: InstanceName,
  landed: Option(#(Update, Undo)),
) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Reloading(_, accumulator, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_equals_omega(expected, omega) {
                True -> Error(kernel_error.TargetUnchanged(name))
                False ->
                  case landed {
                    None ->
                      Ok(put_instance(
                        state,
                        name,
                        InstanceCtor(
                          ..inst,
                          state: Unloading(
                            accumulator: accumulator,
                            resolution: omega,
                          ),
                        ),
                      ))
                    Some(#(update, undo)) ->
                      case validate_update(update, inst.provides, name) {
                        Error(err) -> Error(err)
                        Ok(accepted) ->
                          case validate_undo(undo, inst.provides, name) {
                            Error(err) -> Error(err)
                            Ok(_) ->
                              Ok(put_instance(
                                state,
                                name,
                                InstanceCtor(
                                  ..inst,
                                  bindings: bindings.from_update(accepted),
                                  state: Unloading(
                                    accumulator: [undo, ..accumulator],
                                    resolution: omega,
                                  ),
                                ),
                              ))
                          }
                      }
                  }
              }
          }
        _ -> Error(kernel_error.NotReloading(name))
      }
  }
}

/// L-Divert abort（p37）：不调用迭代器，bindings 与 accumulator 不变，转 Unloading。
pub fn divert_without_step(
  state: State,
  name: InstanceName,
) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Reloading(_, accumulator, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_equals_omega(expected, omega) {
                True -> Error(kernel_error.TargetUnchanged(name))
                False ->
                  Ok(put_instance(
                    state,
                    name,
                    InstanceCtor(
                      ..inst,
                      state: Unloading(
                        accumulator: accumulator,
                        resolution: omega,
                      ),
                    ),
                  ))
              }
          }
        _ -> Error(kernel_error.NotReloading(name))
      }
  }
}

/// L-Leave（p37）：Active 且 target≠ω 时转 Unloading，保留 g 与 ω，
/// 按 sorted_keys 发出 UnexposeService。
pub fn leave(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Active(accumulator, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_equals_omega(expected, omega) {
                True -> Error(kernel_error.TargetUnchanged(name))
                False -> {
                  let actions =
                    bindings.table(inst.bindings)
                    |> sorted_keys
                    |> list.map(fn(key) { action.UnexposeService(key, name) })
                  Ok(#(
                    put_instance(
                      state,
                      name,
                      InstanceCtor(
                        ..inst,
                        state: Unloading(
                          accumulator: accumulator,
                          resolution: omega,
                        ),
                      ),
                    ),
                    actions,
                  ))
                }
              }
          }
        _ -> Error(kernel_error.NotActive(name))
      }
  }
}

/// L-Unload（p37）：守卫 ¬relied_n 下唯一应用累加器的规则；按 LIFO 发出 RunUndo
/// 后 StopComponent，bindings 复原为 apply_undos 的结果，θ→Inactive 并丢弃 ω。
pub fn unload(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Unloading(accumulator, _omega) ->
          case derivation.is_relied_on(state, name) {
            True -> Error(kernel_error.ReliedOn(name))
            False -> {
              let restored =
                derivation.apply_undos(
                  bindings.table(inst.bindings),
                  accumulator,
                )
              // 正常路径必然 Ok：每次接受的 update 都已校验 dom ⊆ provides，
              // Withdraw 只删键、Restore 只写已校验的 provides 内键；
              // Error 只可能来自手工构造的非法 accumulator。
              case update_new(inst.provides, restored) {
                Ok(wrapped) -> {
                  let actions =
                    list.append(
                      list.map(accumulator, fn(undo) {
                        action.RunUndo(name, undo)
                      }),
                      [action.StopComponent(name)],
                    )
                  Ok(#(
                    put_instance(
                      state,
                      name,
                      InstanceCtor(
                        ..inst,
                        bindings: bindings.from_update(wrapped),
                        state: Inactive,
                      ),
                    ),
                    actions,
                  ))
                }
                Error(UndeclaredKey(key)) ->
                  Error(kernel_error.UndeclaredUndoKey(name, key))
              }
            }
          }
        _ -> Error(kernel_error.NotUnloading(name))
      }
  }
}

/// §4.4 Failure（p56）：θ=Reloading 时记 outcome、转 Unloading(g, ω)，
/// 不应用本步 update/undo、不入 g，无 Action。
pub fn fail(
  state: State,
  name: InstanceName,
  reason: String,
) -> Result(State, KernelError) {
  case lookup(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(inst) ->
      case inst.state {
        Reloading(_, accumulator, omega) ->
          Ok(put_instance(
            state,
            name,
            InstanceCtor(
              ..inst,
              outcome: Some(reason),
              state: Unloading(accumulator: accumulator, resolution: omega),
            ),
          ))
        _ -> Error(kernel_error.NotReloading(name))
      }
  }
}
