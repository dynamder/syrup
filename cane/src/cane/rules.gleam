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
import gleam/result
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

fn lookup_instance(
  state: State,
  name: InstanceName,
) -> Result(Instance, KernelError) {
  case lookup(state, name) {
    Ok(inst) -> Ok(inst)
    Error(err) -> Error(kernel_error.UnknownInstance(err))
  }
}

fn require_inactive(
  inst: Instance,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case inst.state {
    Inactive -> Ok(Nil)
    _ -> Error(kernel_error.NotInactive(name))
  }
}

fn require_error_free(
  inst: Instance,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case inst.outcome {
    None -> Ok(Nil)
    Some(_) -> Error(kernel_error.Failed(name))
  }
}

fn require_target_available(
  state: State,
  name: InstanceName,
) -> Result(Resolution, KernelError) {
  case derivation.expected_resolution(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(None) -> Error(kernel_error.TargetUnavailable(name))
    Ok(Some(omega)) -> Ok(omega)
  }
}

fn require_reloading(
  inst: Instance,
  name: InstanceName,
) -> Result(#(Iterator, List(Undo), Resolution), KernelError) {
  case inst.state {
    Reloading(remaining, accumulator, omega) ->
      Ok(#(remaining, accumulator, omega))
    _ -> Error(kernel_error.NotReloading(name))
  }
}

fn require_active(
  inst: Instance,
  name: InstanceName,
) -> Result(#(List(Undo), Resolution), KernelError) {
  case inst.state {
    Active(accumulator, omega) -> Ok(#(accumulator, omega))
    _ -> Error(kernel_error.NotActive(name))
  }
}

fn require_unloading(
  inst: Instance,
  name: InstanceName,
) -> Result(#(List(Undo), Resolution), KernelError) {
  case inst.state {
    Unloading(accumulator, omega) -> Ok(#(accumulator, omega))
    _ -> Error(kernel_error.NotUnloading(name))
  }
}

fn require_target_equals(
  state: State,
  name: InstanceName,
  omega: Resolution,
) -> Result(Nil, KernelError) {
  case derivation.expected_resolution(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(expected) ->
      case target_equals_omega(expected, omega) {
        True -> Ok(Nil)
        False -> Error(kernel_error.TargetDrifted(name))
      }
  }
}

fn require_target_differs(
  state: State,
  name: InstanceName,
  omega: Resolution,
) -> Result(Nil, KernelError) {
  case derivation.expected_resolution(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(expected) ->
      case target_equals_omega(expected, omega) {
        True -> Error(kernel_error.TargetUnchanged(name))
        False -> Ok(Nil)
      }
  }
}

fn require_not_relied_on(
  state: State,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case derivation.is_relied_on(state, name) {
    True -> Error(kernel_error.ReliedOn(name))
    False -> Ok(Nil)
  }
}

fn require_retired(
  inst: Instance,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case inst.retired {
    True -> Ok(Nil)
    False -> Error(kernel_error.NotRetired(name))
  }
}

fn require_bindings_empty(
  inst: Instance,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case dict.is_empty(bindings.table(inst.bindings)) {
    True -> Ok(Nil)
    False -> Error(kernel_error.BindingsNotEmpty(name))
  }
}

fn require_no_children(
  state: State,
  name: InstanceName,
) -> Result(Nil, KernelError) {
  case has_children(state, name) {
    True -> Error(kernel_error.RemovingWithChildren(name))
    False -> Ok(Nil)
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
  use _ <- result.try(case first_duplicate(deps) {
    Some(key) -> Error(kernel_error.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case first_duplicate(provides) {
    Some(key) -> Error(kernel_error.DuplicateKeyInComponent(key))
    None -> Ok(Nil)
  })
  use _ <- result.try(case dict.has_key(state.instances, name) {
    True -> Error(kernel_error.DuplicateName(name))
    False -> Ok(Nil)
  })
  use _ <- result.try(case find_provider_conflict(state, provides) {
    Some(#(key, other)) -> Error(kernel_error.DuplicateProvider(key, other))
    None -> Ok(Nil)
  })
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
  use new_state <- result.try(insert(bumped, name, component))
  Ok(#(new_state, name))
}

/// O-Retire（p34）：只写 retired，对所有生命周期状态无条件、不级联；幂等。
pub fn retire(state: State, name: InstanceName) -> Result(State, KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  case inst.retired {
    True -> Ok(state)
    False -> Ok(put_instance(state, name, InstanceCtor(..inst, retired: True)))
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
  use inst <- result.try(lookup_instance(state, name))
  use _ <- result.try(require_retired(inst, name))
  use _ <- result.try(require_inactive(inst, name))
  use _ <- result.try(require_bindings_empty(inst, name))
  use _ <- result.try(require_no_children(state, name))
  Ok(StateCtor(
    instances: dict.delete(state.instances, name),
    unowned: state.unowned,
    next_generated: state.next_generated,
  ))
}

/// L-Begin（p36）：θ=Inactive 且 error-free、target≠⊥ 时固化 ω 并进入 Reloading。
/// 不发布提供键、无 Action。
pub fn begin(state: State, name: InstanceName) -> Result(State, KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use _ <- result.try(require_inactive(inst, name))
  use _ <- result.try(require_error_free(inst, name))
  use omega <- result.try(require_target_available(state, name))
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

/// L-Iter（p36）：应用一次 Yield，要求 target=ω；新 undo 前插、remaining 重新绑定
/// owner。update 的 provides 不符时显式拒绝。
pub fn advance(
  state: State,
  name: InstanceName,
  update: Update,
  undo: Undo,
  next: Iterator,
) -> Result(#(State, List(action.Action)), KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(_, accumulator, omega) <- result.try(require_reloading(inst, name))
  use _ <- result.try(require_target_equals(state, name, omega))
  use accepted <- result.try(validate_update(update, inst.provides, name))
  use _ <- result.try(validate_undo(undo, inst.provides, name))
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

/// L-Finish（p36；本编码的终止步）：θ→Active(g, ω)，不携带 δ；
/// 按 sorted_keys 发出 ExposeService。
pub fn finish(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(_, accumulator, omega) <- result.try(require_reloading(inst, name))
  use _ <- result.try(require_target_equals(state, name, omega))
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
        state: Active(accumulator: accumulator, resolution: omega),
      ),
    ),
    actions,
  ))
}

/// L-Divert landing（p37）：target≠ω 时从 Reloading 转 Unloading；
/// landed 为 Some 时应用该步 update/undo，None 时恒等。不执行逆操作、不清栈。
pub fn divert(
  state: State,
  name: InstanceName,
  landed: Option(#(Update, Undo)),
) -> Result(State, KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(_, accumulator, omega) <- result.try(require_reloading(inst, name))
  use _ <- result.try(require_target_differs(state, name, omega))
  case landed {
    None ->
      Ok(put_instance(
        state,
        name,
        InstanceCtor(
          ..inst,
          state: Unloading(accumulator: accumulator, resolution: omega),
        ),
      ))
    Some(#(update, undo)) -> {
      use accepted <- result.try(validate_update(update, inst.provides, name))
      use _ <- result.try(validate_undo(undo, inst.provides, name))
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

/// L-Divert abort（p37）：不调用迭代器，bindings 与 accumulator 不变，转 Unloading。
pub fn divert_without_step(
  state: State,
  name: InstanceName,
) -> Result(State, KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(_, accumulator, omega) <- result.try(require_reloading(inst, name))
  use _ <- result.try(require_target_differs(state, name, omega))
  Ok(put_instance(
    state,
    name,
    InstanceCtor(
      ..inst,
      state: Unloading(accumulator: accumulator, resolution: omega),
    ),
  ))
}

/// L-Leave（p37）：Active 且 target≠ω 时转 Unloading，保留 g 与 ω，
/// 按 sorted_keys 发出 UnexposeService。
pub fn leave(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(accumulator, omega) <- result.try(require_active(inst, name))
  use _ <- result.try(require_target_differs(state, name, omega))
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
        state: Unloading(accumulator: accumulator, resolution: omega),
      ),
    ),
    actions,
  ))
}

/// L-Unload（p37）：守卫 ¬relied_n 下唯一应用累加器的规则；按 LIFO 发出 RunUndo
/// 后 StopComponent，bindings 复原为 apply_undos 的结果，θ→Inactive 并丢弃 ω。
pub fn unload(
  state: State,
  name: InstanceName,
) -> Result(#(State, List(action.Action)), KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(accumulator, _omega) <- result.try(require_unloading(inst, name))
  use _ <- result.try(require_not_relied_on(state, name))
  let restored =
    derivation.apply_undos(bindings.table(inst.bindings), accumulator)
  // 正常路径必然 Ok：每次接受的 update 都已校验 dom ⊆ provides，
  // Withdraw 只删键、Restore 只写已校验的 provides 内键；
  // Error 只可能来自手工构造的非法 accumulator。
  use wrapped <- result.try(case update_new(inst.provides, restored) {
    Ok(wrapped) -> Ok(wrapped)
    Error(UndeclaredKey(key)) ->
      Error(kernel_error.UndeclaredUndoKey(name, key))
  })
  let actions =
    list.append(list.map(accumulator, fn(undo) { action.RunUndo(name, undo) }), [
      action.StopComponent(name),
    ])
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

/// §4.4 Failure（p56）：θ=Reloading 时记 outcome、转 Unloading(g, ω)，
/// 不应用本步 update/undo、不入 g，无 Action。
pub fn fail(
  state: State,
  name: InstanceName,
  reason: String,
) -> Result(State, KernelError) {
  use inst <- result.try(lookup_instance(state, name))
  use #(_, accumulator, omega) <- result.try(require_reloading(inst, name))
  Ok(put_instance(
    state,
    name,
    InstanceCtor(
      ..inst,
      outcome: Some(reason),
      state: Unloading(accumulator: accumulator, resolution: omega),
    ),
  ))
}
