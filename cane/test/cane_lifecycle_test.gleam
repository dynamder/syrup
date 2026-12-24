import cane/kernel/env.{
  type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type Loading, type Unloading, Child,
  active_parts, loading_parts, loading_pending, unloading_parts,
}
import cane/kernel/operations
import cane/kernel/query
import cane/kernel/step as kernel_step
import cane/model/changes
import cane/model/effect
import cane/model/identity
import cane/model/protocol
import cane/model/values
import gleam/dict
import gleam/dynamic
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import support/consistency
import support/driver
import support/fixtures

fn active_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Active) {
  let assert Some(ActiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn inactive_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Inactive) {
  let assert Some(InactiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn loading_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Loading) {
  let assert Some(LoadingEntry(instance)) = env.find(env_state, id)
  instance
}

fn unloading_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Unloading) {
  let assert Some(UnloadingEntry(instance)) = env.find(env_state, id)
  instance
}

fn generated_id(index: Int) -> identity.InstanceId {
  identity.instance_id(fixtures.global(), identity.generated(index))
}

fn run_effect_token(actions: List(protocol.Action)) -> Int {
  let assert [protocol.RunEffect(_, token, _)] = actions
  token
}

fn has_reject(actions: List(protocol.Action)) -> Bool {
  list.any(actions, fn(action) {
    case action {
      protocol.Reject(_) -> True
      _ -> False
    }
  })
}

fn action_name(provider: identity.InstanceId) -> String {
  identity.id_name(provider)
  |> identity.name_to_string
}

fn unexpose_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(action) {
    case action {
      protocol.UnexposeService(_, provider) -> Ok(action_name(provider))
      _ -> Error(Nil)
    }
  })
}

fn stop_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(action) {
    case action {
      protocol.StopComponent(id) -> Ok(action_name(id))
      _ -> Error(Nil)
    }
  })
}

fn best_effort_custom_positions(
  actions: List(protocol.Action),
) -> List(String) {
  list.filter_map(actions, fn(action) {
    case action {
      protocol.RunCustomBestEffort(id, _) -> Ok(action_name(id))
      _ -> Error(Nil)
    }
  })
}

fn run_custom_ids(actions: List(protocol.Action)) -> List(identity.InstanceId) {
  list.filter_map(actions, fn(action) {
    case action {
      protocol.RunCustom(id, _) -> Ok(id)
      _ -> Error(Nil)
    }
  })
}

fn expose_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(action) {
    case action {
      protocol.ExposeService(_, provider) -> Ok(action_name(provider))
      _ -> Error(Nil)
    }
  })
}

fn instantiate_children(children: List(effect.Component)) -> effect.Iterator {
  case children {
    [] -> effect.done()
    [child, ..rest] ->
      effect.from_fn(fn() {
        Some(effect.Instantiate(child, fn(_) { instantiate_children(rest) }))
      })
  }
}

fn looping_iterator(table: values.ServiceTable) -> effect.Iterator {
  effect.from_fn(fn() {
    Some(
      effect.Yield(changes.table_only(table), effect.no_effect(), fn(_) {
        looping_iterator(table)
      }),
    )
  })
}

fn self_instantiating_component() -> effect.Component {
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Instantiate(self_instantiating_component(), fn(_) {
          effect.done()
        }),
      )
    })
  fixtures.component_with_effect([], [], iter)
}

fn panic_parent_iterator(
  child: effect.Component,
  parent_table: values.ServiceTable,
  callback: fn() -> Nil,
) -> effect.Iterator {
  effect.from_fn(fn() {
    Some(
      effect.Instantiate(child, fn(_) {
        effect.from_fn(fn() {
          Some(
            effect.Yield(
              changes.delta_with_custom(parent_table, [], callback),
              effect.no_effect(),
              fn(_) { effect.done() },
            ),
          )
        })
      }),
    )
  })
}

fn flipped_loading_consumer(consumer: effect.Component) -> Env {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let assert Ok(env_state) =
    operations.insert(env_state, fixtures.id("C"), consumer)
  let c_inactive = inactive_instance(env_state, fixtures.id("C"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("C"), c_inactive)
  let assert Ok(env_state) = operations.retire(env_state, fixtures.id("D"))
  let d_active = active_instance(env_state, fixtures.id("D"))
  let assert Ok(#(env_state, _)) =
    operations.stop_providing(env_state, fixtures.id("D"), d_active)
  env_state
}

fn chained_component(depth: Int) -> effect.Component {
  let provide = fixtures.key("ns/chain-" <> int.to_string(depth))
  let iter = case depth {
    0 -> effect.done()
    _ ->
      effect.from_fn(fn() {
        Some(
          effect.Instantiate(chained_component(depth - 1), fn(_) {
            effect.done()
          }),
        )
      })
  }
  fixtures.component_with_effect([], [provide], iter)
}

pub fn iterator_exhaustion_completes_loading_test() {
  let component =
    fixtures.multi_step_component([], fixtures.key("ns/b"), ["b1", "b2"])
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("B"), component), 20)
  let instance = active_instance(env_state, fixtures.id("B"))
  assert fixtures.read_table(values.to_raw(instance.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/b", "b2")]))
  assert actions
    == [protocol.ExposeService(fixtures.key("ns/b"), fixtures.id("B"))]
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn kernel_defers_side_effect_and_does_not_execute_it_test() {
  let assert Ok(service_table) =
    values.verify([fixtures.key("ns/x")], fixtures.table([#("ns/x", "x")]))
  let side_effect = fn() { panic as "kernel must not execute side effect body" }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(service_table), side_effect, fn(_) {
          effect.done()
        }),
      )
    })
  let component =
    fixtures.component_with_effect([], [fixtures.key("ns/x")], iter)
  let #(env_state, actions) =
    kernel_step.step(
      env.empty(),
      protocol.Insert(fixtures.id("X"), component),
      10,
    )
  assert case actions {
    [protocol.RunEffect(id, _, _)] -> id == fixtures.id("X")
    _ -> False
  }
  let loading = loading_instance(env_state, fixtures.id("X"))
  assert case loading_pending(loading) {
    Some(_) -> True
    None -> False
  }
  assert !query.is_settled(env_state)
  assert query.is_quiescent(env_state)
}

pub fn failure_keeps_parent_and_sibling_intact_test() {
  let failing = fixtures.failing_component([], [fixtures.key("ns/f")], "boom")
  let sibling = fixtures.simple_component([], fixtures.key("ns/s"), "s-value")
  let parent_iter = instantiate_children([failing, sibling])
  let parent =
    fixtures.component_with_effect([], [fixtures.key("ns/p")], parent_iter)
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("P"), parent), 40)
  assert !has_reject(actions)
  let failing_id = generated_id(0)
  let sibling_id = generated_id(1)
  let failed = inactive_instance(env_state, failing_id)
  assert failed.data.parent == Child(fixtures.id("P"))
  assert failed.data.outcome == Some("boom")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert !failed.data.retired
  let sibling_instance = active_instance(env_state, sibling_id)
  assert sibling_instance.data.parent == Child(fixtures.id("P"))
  let parent_instance = active_instance(env_state, fixtures.id("P"))
  assert parent_instance.data.parent == instance.Root
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/s", "s-value")]))
  assert consistency.inconsistencies(env_state) == []
}

pub fn failure_rolls_back_accumulated_undo_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let provides = [fixtures.key("ns/c")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let callback = fn() {
    panic as "kernel must not execute custom during failure rollback"
  }
  let delta =
    changes.delta_with_custom(
      service_table,
      [
        #(fixtures.key("ns/d"), fixtures.entry("d1")),
      ],
      callback,
    )
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(delta, effect.no_effect(), fn(_) {
          effect.from_fn(fn() { Some(effect.Raise("boom")) })
        }),
      )
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let #(env_state, actions) =
    driver.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 30)
  let consumer_instance = inactive_instance(env_state, fixtures.id("C"))
  assert consumer_instance.data.outcome == Some("boom")
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  assert run_custom_ids(actions) == [fixtures.id("C")]
  assert consistency.inconsistencies(env_state) == []
}

pub fn provider_cannot_unload_while_dependent_active_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("C"),
        fixtures.simple_component(
          [fixtures.key("ns/d")],
          fixtures.key("ns/c"),
          "c-value",
        ),
      ),
      20,
    )
  let assert Ok(env_state) = operations.retire(env_state, fixtures.id("D"))
  let d_active = active_instance(env_state, fixtures.id("D"))
  let assert Ok(#(env_state, actions)) =
    operations.stop_providing(env_state, fixtures.id("D"), d_active)
  assert actions
    == [protocol.UnexposeService(fixtures.key("ns/d"), fixtures.id("D"))]
  let d_unloading = unloading_instance(env_state, fixtures.id("D"))
  assert operations.finish_unloading(env_state, fixtures.id("D"), d_unloading)
    == Error(protocol.ReliedOn(fixtures.id("D")))
  assert case env.find(env_state, fixtures.id("D")) {
    Some(UnloadingEntry(_)) -> True
    _ -> False
  }
  assert query.read(env_state, fixtures.id("C"), fixtures.key("ns/d"), [])
    == Ok(fixtures.value("d-value"))
}

fn pending_consumer_with_flipped_target(
  callback: fn() -> Nil,
) -> #(Env, identity.InstanceId, Int) {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let assert Ok(service_table) =
    values.verify([fixtures.key("ns/b")], fixtures.table([#("ns/b", "b1")]))
  let delta = changes.delta_with_custom(service_table, [], callback)
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/b")],
      iter,
    )
  let #(env_state, actions) =
    kernel_step.step(env_state, protocol.Insert(fixtures.id("B"), consumer), 20)
  let token = run_effect_token(actions)
  let #(env_state, retire_actions) =
    kernel_step.step(env_state, protocol.Retire(fixtures.id("D")), 20)
  assert retire_actions
    == [protocol.UnexposeService(fixtures.key("ns/d"), fixtures.id("D"))]
  #(env_state, fixtures.id("B"), token)
}

pub fn target_flip_waits_landing_test() {
  let callback = fn() {
    panic as "kernel must not execute custom during landing unload"
  }
  let #(env_state, consumer_id, token) =
    pending_consumer_with_flipped_target(callback)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      consumer_id,
      token,
      Ok(dynamic.string("result")),
      kernel_step.Land,
      20,
    )
  assert !has_reject(actions)
  assert run_custom_ids(actions) == [consumer_id]
  let consumer = inactive_instance(after, consumer_id)
  assert !consumer.data.retired
  assert dict.is_empty(values.to_raw(consumer.data.service_table))
  let provider = inactive_instance(after, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert consistency.inconsistencies(after) == []
}

pub fn target_flip_waits_abort_test() {
  let callback = fn() { panic as "kernel must not execute custom" }
  let #(env_state, consumer_id, token) =
    pending_consumer_with_flipped_target(callback)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      consumer_id,
      token,
      Ok(dynamic.string("result")),
      kernel_step.Abort,
      20,
    )
  assert !has_reject(actions)
  assert run_custom_ids(actions) == [consumer_id]
  let consumer = inactive_instance(after, consumer_id)
  assert !consumer.data.retired
  assert dict.is_empty(values.to_raw(consumer.data.service_table))
  let provider = inactive_instance(after, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert consistency.inconsistencies(after) == []
}

pub fn precomputed_change_validates_base_before_applying_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let provides = [fixtures.key("ns/c")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let delta =
    changes.delta(service_table, [
      #(fixtures.key("ns/d"), fixtures.entry("d1")),
    ])
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let #(env_state, staged_actions) =
    kernel_step.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 20)
  let token = run_effect_token(staged_actions)
  let assert Ok(empty_table) = values.verify([fixtures.key("ns/d")], dict.new())
  let assert Ok(env_state) =
    env.set_service_table(env_state, fixtures.id("D"), empty_table)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      token,
      Ok(dynamic.string("result")),
      kernel_step.Land,
      20,
    )
  assert actions
    == [
      protocol.StopComponent(fixtures.id("C")),
      protocol.Reject(protocol.UnboundDependency(
        fixtures.id("C"),
        fixtures.key("ns/d"),
      )),
    ]
  let consumer_instance = inactive_instance(after, fixtures.id("C"))
  assert case consumer_instance.data.outcome {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  let provider_instance = active_instance(after, fixtures.id("D"))
  assert dict.is_empty(values.to_raw(provider_instance.data.service_table))
  assert dict.is_empty(query.visible_services(after, fixtures.global()))
}

pub fn retired_instance_stays_in_env_inactive_with_empty_table_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let #(env_state, retire_actions) =
    driver.step(env_state, protocol.Retire(fixtures.id("D")), 20)
  let provider = inactive_instance(env_state, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert !has_reject(retire_actions)
  assert stop_positions(retire_actions) == ["D"]
  assert consistency.inconsistencies(env_state) == []
}

pub fn remove_preconditions_and_child_rejection_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("P"),
        fixtures.simple_component([], fixtures.key("ns/p"), "p-value"),
      ),
      20,
    )
  assert operations.remove(env_state, fixtures.id("P"))
    == Error(protocol.NotInactive(fixtures.id("P")))
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(fixtures.id("P")), 20)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.id("P"))
  assert !env.has_instance(env_state, fixtures.id("P"))
  let waiting =
    fixtures.simple_component(
      [fixtures.key("ns/missing")],
      fixtures.key("ns/q"),
      "q-value",
    )
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(fixtures.id("Q"), waiting), 20)
  assert operations.remove(env_state, fixtures.id("Q"))
    == Error(protocol.NotRetired(fixtures.id("Q")))
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("R"),
        fixtures.simple_component([], fixtures.key("ns/r"), "r-value"),
      ),
      20,
    )
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(fixtures.id("R")), 20)
  let assert Ok(leftover) =
    values.verify([fixtures.key("ns/r")], fixtures.table([#("ns/r", "r-left")]))
  let assert Ok(env_state) =
    env.set_service_table(env_state, fixtures.id("R"), leftover)
  assert operations.remove(env_state, fixtures.id("R"))
    == Error(protocol.ServiceTableNotEmpty(fixtures.id("R")))
  let child =
    fixtures.simple_component([], fixtures.key("ns/child"), "child-value")
  let parent =
    fixtures.component_with_effect(
      [],
      [fixtures.key("ns/parent")],
      instantiate_children([child]),
    )
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(fixtures.id("PARENT"), parent), 30)
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(fixtures.id("PARENT")), 30)
  assert operations.remove(env_state, fixtures.id("PARENT"))
    == Error(protocol.RemovingWithChildren(fixtures.id("PARENT")))
  let child_id = generated_id(0)
  let assert Ok(env_state) = operations.remove(env_state, child_id)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.id("PARENT"))
  assert !env.has_instance(env_state, child_id)
  assert !env.has_instance(env_state, fixtures.id("PARENT"))
}

pub fn unload_clears_own_table_and_restores_provider_entry_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let consumer =
    fixtures.component_with_deltas(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/c")],
      [
        #(fixtures.table([#("ns/c", "c1")]), [
          #(fixtures.key("ns/d"), fixtures.entry("d1")),
        ]),
      ],
    )
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 20)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d1"), #("ns/c", "c1")]))
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(fixtures.id("C")), 40)
  let consumer_instance = inactive_instance(env_state, fixtures.id("C"))
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(fixtures.id("D")), 20)
  assert dict.is_empty(query.visible_services(env_state, fixtures.global()))
  assert consistency.inconsistencies(env_state) == []
}

pub fn activation_step_limit_is_enforced_test() {
  let assert Ok(service_table) =
    values.verify(
      [fixtures.key("ns/loop")],
      fixtures.table([#("ns/loop", "loop-value")]),
    )
  let component =
    fixtures.component_with_effect(
      [],
      [fixtures.key("ns/loop")],
      looping_iterator(service_table),
    )
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("L"), component), 2)
  assert actions
    == [
      protocol.StopComponent(fixtures.id("L")),
      protocol.Reject(protocol.StepLimitExceeded),
    ]
  let failed = inactive_instance(env_state, fixtures.id("L"))
  assert case failed.data.outcome {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert !failed.data.retired
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn ancestor_reinstantiation_is_rejected_test() {
  let #(env_state, actions) =
    driver.step(
      env.empty(),
      protocol.Insert(fixtures.id("P"), self_instantiating_component()),
      20,
    )
  assert actions
    == [
      protocol.Reject(protocol.AncestorReinstantiation(
        generated_id(0),
        fixtures.id("P"),
      )),
    ]
  assert !env.has_instance(env_state, fixtures.id("P"))
  assert !env.has_instance(env_state, generated_id(0))
}

pub fn panic_path_removes_subtree_children_first_test() {
  let assert Ok(child_table) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c")]))
  let child_callback = fn() {
    panic as "panic child custom must not run in kernel"
  }
  let child_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(child_table, [], child_callback),
          effect.no_effect(),
          fn(_) { effect.done() },
        ),
      )
    })
  let child =
    fixtures.component_with_effect([], [fixtures.key("ns/c")], child_iter)
  let assert Ok(parent_table) =
    values.verify([fixtures.key("ns/p")], fixtures.table([#("ns/p", "p")]))
  let parent_callback = fn() {
    panic as "panic parent custom must not run in kernel"
  }
  let parent_iter = panic_parent_iterator(child, parent_table, parent_callback)
  let parent =
    fixtures.component_with_effect([], [fixtures.key("ns/p")], parent_iter)
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("P"), parent), 40)
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      20,
    )
  let child_id = generated_id(0)
  assert env.has_instance(env_state, fixtures.id("P"))
  assert env.has_instance(env_state, child_id)
  let #(after, actions) =
    kernel_step.panic_instance(env_state, fixtures.id("P"))
  assert !env.has_instance(after, fixtures.id("P"))
  assert !env.has_instance(after, child_id)
  assert env.has_instance(after, fixtures.id("S"))
  assert fixtures.read_table(query.visible_services(after, fixtures.global()))
    == fixtures.read_table(fixtures.table([#("ns/s", "s-value")]))
  assert unexpose_positions(actions) == ["$0", "P"]
  assert best_effort_custom_positions(actions) == ["$0", "P"]
  assert stop_positions(actions) == ["$0", "P"]
  assert consistency.inconsistencies(after) == []
}

pub fn side_effect_failure_leaves_no_env_trace_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let provides = [fixtures.key("ns/c")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let callback = fn() {
    panic as "custom from failed pending step must not be registered"
  }
  let delta =
    changes.delta_with_custom(
      service_table,
      [
        #(fixtures.key("ns/d"), fixtures.entry("d1")),
      ],
      callback,
    )
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let #(env_state, staged_actions) =
    kernel_step.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 20)
  let token = run_effect_token(staged_actions)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      token,
      Error("timeout"),
      kernel_step.Land,
      20,
    )
  assert !has_reject(actions)
  assert run_custom_ids(actions) == []
  let consumer_instance = inactive_instance(after, fixtures.id("C"))
  assert consumer_instance.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  assert fixtures.read_table(query.visible_services(after, fixtures.global()))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  assert consistency.inconsistencies(after) == []
}

pub fn insert_anonymous_event_loads_fresh_instance_test() {
  let component =
    fixtures.simple_component([], fixtures.key("ns/anon"), "anon-value")
  let #(env_state, actions) =
    driver.step(
      env.empty(),
      protocol.InsertAnonymous(fixtures.namespace("alpha"), component),
      20,
    )
  let anon_id =
    identity.instance_id(fixtures.namespace("alpha"), identity.generated(0))
  assert expose_positions(actions) == ["$0"]
  assert env.has_instance(env_state, anon_id)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("alpha"),
    ))
    == fixtures.read_table(fixtures.table([#("ns/anon", "anon-value")]))
  assert consistency.inconsistencies(env_state) == []
}

pub fn resume_invalid_step_rolls_back_and_does_not_poison_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let provides = [fixtures.key("ns/c")]
  let assert Ok(step1_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let assert Ok(step2_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c2")]))
  let step1 =
    changes.delta(step1_table, [
      #(fixtures.key("ns/d"), fixtures.entry("d1")),
    ])
  let step2 =
    changes.delta(step2_table, [
      #(fixtures.key("ns/x"), fixtures.entry("x")),
    ])
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(step1, effect.no_effect(), fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(step2, effect.no_effect(), fn(_) { effect.done() }),
            )
          })
        }),
      )
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let #(env_state, actions) =
    driver.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 20)
  assert actions
    == [
      protocol.StopComponent(fixtures.id("C")),
      protocol.Reject(protocol.UndeclaredDependencyKey(
        fixtures.id("C"),
        fixtures.key("ns/x"),
      )),
    ]
  let failed = inactive_instance(env_state, fixtures.id("C"))
  assert case failed.data.outcome {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  assert consistency.inconsistencies(env_state) == []
  let #(env_state, follow_actions) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      20,
    )
  assert !has_reject(follow_actions)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([#("ns/d", "d0"), #("ns/s", "s-value")]),
    )
}

pub fn fuel_allows_exactly_fuel_steps_test() {
  let component =
    fixtures.multi_step_component([], fixtures.key("ns/b"), ["b1", "b2"])
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("B"), component), 2)
  assert !has_reject(actions)
  assert actions
    == [protocol.ExposeService(fixtures.key("ns/b"), fixtures.id("B"))]
  let instance = active_instance(env_state, fixtures.id("B"))
  assert fixtures.read_table(values.to_raw(instance.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/b", "b2")]))
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn zero_fuel_allows_terminal_results_test() {
  let done_component =
    fixtures.component_with_effect([], [fixtures.key("ns/b")], effect.done())
  let #(env_state, done_actions) =
    driver.step(
      env.empty(),
      protocol.Insert(fixtures.id("B"), done_component),
      0,
    )
  assert !has_reject(done_actions)
  let done_instance = active_instance(env_state, fixtures.id("B"))
  assert dict.is_empty(values.to_raw(done_instance.data.service_table))
  let failing = fixtures.failing_component([], [fixtures.key("ns/f")], "boom")
  let #(env_state, fail_actions) =
    driver.step(env_state, protocol.Insert(fixtures.id("F"), failing), 0)
  assert !has_reject(fail_actions)
  let failed = inactive_instance(env_state, fixtures.id("F"))
  assert failed.data.outcome == Some("boom")
  assert stop_positions(fail_actions) == ["F"]
  assert consistency.inconsistencies(env_state) == []
}

pub fn insert_child_requires_fresh_name_and_records_retire_undo_test() {
  let child = fixtures.simple_component([], fixtures.key("ns/c"), "c-value")
  let parent_component =
    fixtures.simple_component([], fixtures.key("ns/p"), "p-value")
  let assert Ok(env_state) =
    operations.insert(env.empty(), fixtures.id("P"), parent_component)
  let parent_inactive = inactive_instance(env_state, fixtures.id("P"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("P"), parent_inactive)
  let fresh = generated_id(0)
  assert operations.insert_child(
      env_state,
      fixtures.id("X"),
      fixtures.id("P"),
      child,
    )
    == Error(protocol.ChildNameNotFresh(fixtures.id("X")))
  let stale = generated_id(5)
  assert operations.insert_child(env_state, stale, fixtures.id("P"), child)
    == Error(protocol.ChildNameNotFresh(stale))
  let assert Ok(inserted) =
    operations.insert_child(env_state, fresh, fixtures.id("P"), child)
  let child_instance = inactive_instance(inserted, fresh)
  assert child_instance.data.parent == Child(fixtures.id("P"))
  assert env.node(inserted, fixtures.global()).next_generated == 1
  let parent_loading = loading_instance(inserted, fixtures.id("P"))
  let #(_, undo_stack, _) = loading_parts(parent_loading)
  assert undo_stack == [changes.RetireInstance(fresh)]
}

pub fn insert_child_source_branches_are_rejected_test() {
  let child = fixtures.simple_component([], fixtures.key("ns/c"), "c-value")
  let parent_component =
    fixtures.simple_component([], fixtures.key("ns/p"), "p-value")
  let #(staged, staged_actions) =
    kernel_step.step(
      env.empty(),
      protocol.Insert(fixtures.id("P"), parent_component),
      20,
    )
  assert case staged_actions {
    [protocol.RunEffect(id, _, _)] -> id == fixtures.id("P")
    _ -> False
  }
  assert operations.insert_child(
      staged,
      generated_id(0),
      fixtures.id("P"),
      child,
    )
    == Error(protocol.ChildParentNotInStep(fixtures.id("P")))
  let #(active_env, _) =
    driver.step(
      env.empty(),
      protocol.Insert(fixtures.id("P"), parent_component),
      20,
    )
  assert operations.insert_child(
      active_env,
      generated_id(0),
      fixtures.id("P"),
      child,
    )
    == Error(protocol.ChildParentNotLoading(fixtures.id("P")))
}

pub fn probe_landing_target_flip_lands_step_test() {
  let callback = fn() { panic as "kernel must not execute custom" }
  let provides = [fixtures.key("ns/b")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/b", "b1")]))
  let delta =
    changes.delta_with_custom(
      service_table,
      [#(fixtures.key("ns/d"), fixtures.entry("d1"))],
      callback,
    )
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let env_state = flipped_loading_consumer(consumer)
  let #(after, actions) =
    driver.step_with(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      kernel_step.Land,
      20,
    )
  assert !has_reject(actions)
  assert run_custom_ids(actions) == [fixtures.id("C")]
  let consumer_instance = inactive_instance(after, fixtures.id("C"))
  assert !consumer_instance.data.retired
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  let provider = inactive_instance(after, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert stop_positions(actions) == ["C", "D"]
  assert fixtures.read_table(query.visible_services(after, fixtures.global()))
    == fixtures.read_table(fixtures.table([#("ns/s", "s-value")]))
  assert consistency.inconsistencies(after) == []
}

pub fn probe_abort_target_flip_discards_step_test() {
  let callback = fn() { panic as "custom must not run when step aborted" }
  let provides = [fixtures.key("ns/b")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/b", "b1")]))
  let delta = changes.delta_with_custom(service_table, [], callback)
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let env_state = flipped_loading_consumer(consumer)
  let #(after, actions) =
    driver.step_with(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      kernel_step.Abort,
      20,
    )
  assert !has_reject(actions)
  assert run_custom_ids(actions) == []
  let consumer_instance = inactive_instance(after, fixtures.id("C"))
  assert !consumer_instance.data.retired
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  let provider = inactive_instance(after, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert stop_positions(actions) == ["C", "D"]
  assert consistency.inconsistencies(after) == []
}

pub fn probe_landing_invalid_step_records_failure_test() {
  let provides = [fixtures.key("ns/b")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/b", "b1")]))
  let delta =
    changes.delta(service_table, [#(fixtures.key("ns/x"), fixtures.entry("x"))])
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let env_state = flipped_loading_consumer(consumer)
  let #(after, actions) =
    driver.step_with(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      kernel_step.Land,
      20,
    )
  assert list.any(actions, fn(action) {
    action
    == protocol.Reject(protocol.UndeclaredDependencyKey(
      fixtures.id("C"),
      fixtures.key("ns/x"),
    ))
  })
  let consumer_instance = inactive_instance(after, fixtures.id("C"))
  assert case consumer_instance.data.outcome {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(consumer_instance.data.service_table))
  let provider = inactive_instance(after, fixtures.id("D"))
  assert provider.data.retired
  assert query.is_settled(after)
  assert consistency.inconsistencies(after) == []
}

pub fn same_signature_distinct_components_can_nest_test() {
  let child = fixtures.component_with_identity("child", [], [], effect.done())
  let parent_iter =
    effect.from_fn(fn() {
      Some(effect.Instantiate(child, fn(_) { effect.done() }))
    })
  let parent = fixtures.component_with_identity("parent", [], [], parent_iter)
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("P"), parent), 20)
  assert !has_reject(actions)
  let parent_instance = active_instance(env_state, fixtures.id("P"))
  assert parent_instance.data.parent == instance.Root
  let child_id = generated_id(0)
  let child_instance = active_instance(env_state, child_id)
  assert child_instance.data.parent == Child(fixtures.id("P"))
  assert consistency.inconsistencies(env_state) == []
}

pub fn deep_instantiate_chain_is_not_rejected_by_round_limit_test() {
  let #(env_state, actions) =
    driver.step(
      env.empty(),
      protocol.Insert(fixtures.id("ROOT"), chained_component(60)),
      2,
    )
  assert !has_reject(actions)
  assert env.has_instance(env_state, fixtures.id("ROOT"))
  assert env.has_instance(env_state, generated_id(59))
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn panic_removes_outside_dependents_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("C"),
        fixtures.simple_component(
          [fixtures.key("ns/d")],
          fixtures.key("ns/c"),
          "c-value",
        ),
      ),
      20,
    )
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      20,
    )
  let #(after, actions) =
    kernel_step.panic_instance(env_state, fixtures.id("D"))
  assert !env.has_instance(after, fixtures.id("C"))
  assert !env.has_instance(after, fixtures.id("D"))
  assert env.has_instance(after, fixtures.id("S"))
  assert unexpose_positions(actions) == ["C", "D"]
  assert stop_positions(actions) == ["C", "D"]
  assert fixtures.read_table(query.visible_services(after, fixtures.global()))
    == fixtures.read_table(fixtures.table([#("ns/s", "s-value")]))
  assert consistency.inconsistencies(after) == []
}

pub fn panic_continues_after_remove_failure_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("P"),
        fixtures.simple_component([], fixtures.key("ns/p"), "p-value"),
      ),
      20,
    )
  let bad_id = fixtures.id("bad")
  let good_id = fixtures.id("good")
  let bad =
    instance.new(
      [],
      [fixtures.key("ns/k")],
      effect.done(),
      instance.Child(fixtures.id("P")),
      "bad",
    )
  let good =
    instance.new(
      [],
      [fixtures.key("ns/k2")],
      effect.done(),
      instance.Child(fixtures.id("P")),
      "good",
    )
  let env_state =
    env.put_inactive(env_state, bad_id, bad)
    |> env.put_inactive(good_id, good)
  let assert Ok(bad_table) =
    values.verify(
      [fixtures.key("ns/k")],
      fixtures.table([#("ns/k", "leftover")]),
    )
  let assert Ok(env_state) = env.set_service_table(env_state, bad_id, bad_table)
  let #(after, actions) =
    kernel_step.panic_instance(env_state, fixtures.id("P"))
  assert !env.has_instance(after, good_id)
  assert env.has_instance(after, bad_id)
  assert env.has_instance(after, fixtures.id("P"))
  let p_after = inactive_instance(after, fixtures.id("P"))
  assert p_after.data.retired
  assert dict.is_empty(values.to_raw(p_after.data.service_table))
  assert list.any(actions, fn(action) {
    action == protocol.Reject(protocol.ServiceTableNotEmpty(bad_id))
  })
  assert list.any(actions, fn(action) {
    action == protocol.Reject(protocol.RemovingWithChildren(fixtures.id("P")))
  })
  assert stop_positions(actions) == ["P"]
}

pub fn fail_resume_rollback_failure_keeps_reason_and_leaves_inactive_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let assert Ok(t1) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c1")]))
  let assert Ok(t2) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c2")]))
  let step1 = changes.delta(t1, [#(fixtures.key("ns/d"), fixtures.entry("d1"))])
  let step2 = changes.table_only(t2)
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(step1, effect.no_effect(), fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(step2, effect.no_effect(), fn(_) { effect.done() }),
            )
          })
        }),
      )
    })
  let consumer =
    fixtures.component_with_effect(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/c")],
      iter,
    )
  let #(env_state, staged1) =
    kernel_step.step(env_state, protocol.Insert(fixtures.id("C"), consumer), 20)
  let #(env_state, staged2) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      run_effect_token(staged1),
      Ok(dynamic.string("v")),
      kernel_step.Land,
      20,
    )
  let token2 = run_effect_token(staged2)
  let env_state = env.remove_active(env_state, fixtures.id("D"))
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      token2,
      Error("timeout"),
      kernel_step.Land,
      20,
    )
  assert actions
    == [
      protocol.StopComponent(fixtures.id("C")),
      protocol.Reject(protocol.RollbackFailed(
        fixtures.id("C"),
        protocol.FailureReason("timeout"),
        protocol.UnboundDependency(fixtures.id("C"), fixtures.key("ns/d")),
      )),
    ]
  let failed = inactive_instance(after, fixtures.id("C"))
  assert failed.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
}

pub fn probe_failure_preserves_original_error_when_rollback_fails_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
      ),
      20,
    )
  let assert Ok(bad_table) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c1")]))
  let bad_delta =
    changes.delta(bad_table, [#(fixtures.key("ns/x"), fixtures.entry("x"))])
  let iter =
    effect.from_fn(fn() {
      Some(effect.Yield(bad_delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let consumer =
    fixtures.component_with_effect(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/c")],
      iter,
    )
  let assert Ok(env_state) =
    operations.insert(env_state, fixtures.id("C"), consumer)
  let c_inactive = inactive_instance(env_state, fixtures.id("C"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("C"), c_inactive)
  let c_loading = loading_instance(env_state, fixtures.id("C"))
  let #(remaining, _, committed) = loading_parts(c_loading)
  let patched = case c_loading {
    instance.Instance(data, _) ->
      instance.Instance(
        data,
        instance.Loading(
          remaining: remaining,
          undo: [
            changes.RestoreDependency(
              fixtures.key("ns/d"),
              fixtures.entry("d0"),
            ),
          ],
          committed: committed,
          steps: 0,
          pending: None,
        ),
      )
  }
  let env_state = env.put_loading(env_state, fixtures.id("C"), patched)
  let assert Ok(env_state) = operations.retire(env_state, fixtures.id("D"))
  let d_active = active_instance(env_state, fixtures.id("D"))
  let assert Ok(#(env_state, _)) =
    operations.stop_providing(env_state, fixtures.id("D"), d_active)
  let env_state = env.remove_unloading(env_state, fixtures.id("D"))
  let #(after, actions) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      20,
    )
  let failed = inactive_instance(after, fixtures.id("C"))
  assert case failed.data.outcome {
    Some(reason) ->
      string.contains(reason, "ns/x")
      && string.contains(reason, "undeclared dependency key")
    None -> False
  }
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert actions
    == [
      protocol.StopComponent(fixtures.id("C")),
      protocol.Reject(protocol.RollbackFailed(
        fixtures.id("C"),
        protocol.FailureError(protocol.UndeclaredDependencyKey(
          fixtures.id("C"),
          fixtures.key("ns/x"),
        )),
        protocol.UnboundDependency(fixtures.id("C"), fixtures.key("ns/d")),
      )),
      protocol.ExposeService(fixtures.key("ns/s"), fixtures.id("S")),
    ]
  let s_instance = active_instance(after, fixtures.id("S"))
  assert fixtures.read_table(values.to_raw(s_instance.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/s", "s-value")]))
  assert consistency.inconsistencies(after) == []
}

pub fn discard_loading_keeps_pending_custom_in_undo_stack_test() {
  let callback = fn() { panic as "kernel must not execute custom" }
  let assert Ok(empty_table) = values.verify([], fixtures.empty_table())
  let delta = changes.delta_with_custom(empty_table, [], callback)
  let pending =
    instance.PendingStep(
      token: 0,
      delta: delta,
      effect: effect.no_effect(),
      next: fn(_) { effect.done() },
      landing: False,
    )
  let base =
    instance.new([], [fixtures.key("ns/c")], effect.done(), instance.Root, "c")
  let loading = case base {
    instance.Instance(data, _) ->
      instance.Instance(
        data,
        instance.Loading(
          remaining: effect.done(),
          undo: [changes.Withdraw(fixtures.key("ns/c"))],
          committed: values.empty_providers(),
          steps: 1,
          pending: Some(pending),
        ),
      )
  }
  let env_state = env.put_loading(env.empty(), fixtures.id("C"), loading)
  let assert Ok(after) =
    operations.discard_loading(env_state, fixtures.id("C"), loading)
  let unloading = unloading_instance(after, fixtures.id("C"))
  let #(undo_stack, _) = unloading_parts(unloading)
  assert case undo_stack {
    [changes.Custom(_), changes.Withdraw(key)] -> key == fixtures.key("ns/c")
    _ -> False
  }
}

pub fn first_probe_fuel_exhaustion_records_failure_test() {
  let assert Ok(service_table) =
    values.verify(
      [fixtures.key("ns/loop")],
      fixtures.table([#("ns/loop", "loop-value")]),
    )
  let component =
    fixtures.component_with_effect(
      [],
      [fixtures.key("ns/loop")],
      looping_iterator(service_table),
    )
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("L"), component), 0)
  assert actions
    == [
      protocol.StopComponent(fixtures.id("L")),
      protocol.Reject(protocol.StepLimitExceeded),
    ]
  let failed = inactive_instance(env_state, fixtures.id("L"))
  assert case failed.data.outcome {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert !failed.data.retired
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn fuel_exhaustion_does_not_poison_later_events_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("D"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      20,
    )
  let assert Ok(service_table) =
    values.verify(
      [fixtures.key("ns/loop")],
      fixtures.table([#("ns/loop", "loop-value")]),
    )
  let loop_component =
    fixtures.component_with_effect(
      [],
      [fixtures.key("ns/loop")],
      looping_iterator(service_table),
    )
  let assert Ok(env_state) =
    operations.insert(env_state, fixtures.id("L"), loop_component)
  let l_inactive = inactive_instance(env_state, fixtures.id("L"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("L"), l_inactive)
  let #(env_state, first_actions) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("S"),
        fixtures.simple_component([], fixtures.key("ns/s"), "s-value"),
      ),
      0,
    )
  assert first_actions
    == [
      protocol.StopComponent(fixtures.id("L")),
      protocol.Reject(protocol.StepLimitExceeded),
      protocol.StopComponent(fixtures.id("S")),
      protocol.Reject(protocol.StepLimitExceeded),
    ]
  let l_failed = inactive_instance(env_state, fixtures.id("L"))
  assert l_failed.data.outcome == Some("step limit exceeded")
  assert dict.is_empty(values.to_raw(l_failed.data.service_table))
  assert !l_failed.data.retired
  let s_failed = inactive_instance(env_state, fixtures.id("S"))
  assert s_failed.data.outcome == Some("step limit exceeded")
  assert dict.is_empty(values.to_raw(s_failed.data.service_table))
  assert !s_failed.data.retired
  let #(env_state, next_actions) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("E"),
        fixtures.simple_component([], fixtures.key("ns/e"), "e-value"),
      ),
      20,
    )
  assert next_actions
    == [protocol.ExposeService(fixtures.key("ns/e"), fixtures.id("E"))]
  let e_instance = active_instance(env_state, fixtures.id("E"))
  assert fixtures.read_table(values.to_raw(e_instance.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/e", "e-value")]))
  assert inactive_instance(env_state, fixtures.id("L")).data.outcome
    == Some("step limit exceeded")
  assert inactive_instance(env_state, fixtures.id("S")).data.outcome
    == Some("step limit exceeded")
  assert consistency.inconsistencies(env_state) == []
}

pub fn insert_with_reserved_generated_name_is_rejected_test() {
  let component = fixtures.simple_component([], fixtures.key("ns/c"), "c-value")
  let generated = generated_id(0)
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(generated, component), 20)
  assert actions == [protocol.Reject(protocol.ReservedName(generated))]
  assert !env.has_instance(env_state, generated)
  assert env.node(env_state, fixtures.global()).next_generated == 0
  let anonymous = fixtures.simple_component([], fixtures.key("ns/a"), "a-value")
  let #(env_state, anon_actions) =
    driver.step(
      env_state,
      protocol.InsertAnonymous(fixtures.global(), anonymous),
      20,
    )
  assert !has_reject(anon_actions)
  assert env.has_instance(env_state, generated_id(0))
  assert consistency.inconsistencies(env_state) == []
}

pub fn duplicate_resume_is_rejected_test() {
  let assert Ok(t1) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c1")]))
  let assert Ok(t2) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c2")]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(t1), effect.no_effect(), fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(changes.table_only(t2), effect.no_effect(), fn(_) {
                effect.done()
              }),
            )
          })
        }),
      )
    })
  let component =
    fixtures.component_with_effect([], [fixtures.key("ns/c")], iter)
  let #(env_state, staged1) =
    kernel_step.step(
      env.empty(),
      protocol.Insert(fixtures.id("C"), component),
      20,
    )
  let token1 = run_effect_token(staged1)
  let #(unchanged, wrong_actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      token1 + 100,
      Ok(dynamic.string("r1")),
      kernel_step.Land,
      20,
    )
  assert wrong_actions
    == [
      protocol.Reject(protocol.ResumeTokenMismatch(
        fixtures.id("C"),
        token1,
        token1 + 100,
      )),
    ]
  let pending_after_wrong = loading_instance(unchanged, fixtures.id("C"))
  assert case loading_pending(pending_after_wrong) {
    Some(_) -> True
    None -> False
  }
  assert dict.is_empty(values.to_raw(pending_after_wrong.data.service_table))
  let #(after_step1, staged2) =
    kernel_step.resume_effect_with(
      unchanged,
      fixtures.id("C"),
      token1,
      Ok(dynamic.string("r1")),
      kernel_step.Land,
      20,
    )
  let token2 = run_effect_token(staged2)
  assert token2 != token1
  let #(after_duplicate, duplicate_actions) =
    kernel_step.resume_effect_with(
      after_step1,
      fixtures.id("C"),
      token1,
      Ok(dynamic.string("r1")),
      kernel_step.Land,
      20,
    )
  assert duplicate_actions
    == [
      protocol.Reject(protocol.ResumeTokenMismatch(
        fixtures.id("C"),
        token2,
        token1,
      )),
    ]
  let still_loading = loading_instance(after_duplicate, fixtures.id("C"))
  assert fixtures.read_table(values.to_raw(still_loading.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c1")]))
  let #(final_env, final_actions) =
    kernel_step.resume_effect_with(
      after_duplicate,
      fixtures.id("C"),
      token2,
      Ok(dynamic.string("r2")),
      kernel_step.Land,
      20,
    )
  assert !has_reject(final_actions)
  let active = active_instance(final_env, fixtures.id("C"))
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c2")]))
  assert consistency.inconsistencies(final_env) == []
}

pub fn failed_resume_settle_error_does_not_repeat_actions_test() {
  let assert Ok(t1) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c1")]))
  let assert Ok(t2) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c2")]))
  let callback = fn() { panic as "kernel must not execute custom" }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(t1, [], callback),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(changes.table_only(t2), effect.no_effect(), fn(_) {
                  effect.done()
                }),
              )
            })
          },
        ),
      )
    })
  let component =
    fixtures.component_with_effect([], [fixtures.key("ns/c")], iter)
  let #(env_state, staged1) =
    kernel_step.step(
      env.empty(),
      protocol.Insert(fixtures.id("C"), component),
      20,
    )
  let #(env_state, staged2) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      run_effect_token(staged1),
      Ok(dynamic.string("v")),
      kernel_step.Land,
      20,
    )
  let token2 = run_effect_token(staged2)
  let u_id = fixtures.id("U")
  let providers =
    dict.insert(
      values.empty_providers(),
      fixtures.key("ns/k"),
      fixtures.id("missing"),
    )
  let u_base =
    instance.new([], [fixtures.key("ns/u")], effect.done(), instance.Root, "u")
  let u_unloading = case u_base {
    instance.Instance(data, _) ->
      instance.Instance(
        data,
        instance.Unloading(
          undo: [
            changes.RestoreDependency(fixtures.key("ns/k"), fixtures.entry("x")),
          ],
          providers: providers,
        ),
      )
  }
  let env_state = env.put_unloading(env_state, u_id, u_unloading)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      token2,
      Error("timeout"),
      kernel_step.Land,
      20,
    )
  assert run_custom_ids(actions) == [fixtures.id("C")]
  assert stop_positions(actions) == ["C"]
  let failed = inactive_instance(after, fixtures.id("C"))
  assert failed.data.outcome == Some("timeout")
  assert list.any(actions, fn(action) {
    action
    == protocol.Reject(protocol.UnboundDependency(u_id, fixtures.key("ns/k")))
  })
}

pub fn resume_settle_failure_does_not_misattribute_or_drop_custom_test() {
  let provider_id = fixtures.id("P")
  let peer_id = fixtures.id("X")
  let callback = fn() {
    panic as "kernel must not execute custom from resumed step"
  }
  let assert Ok(p_table) =
    values.verify([fixtures.key("ns/p")], fixtures.table([#("ns/p", "p1")]))
  let p_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(p_table, [], callback),
          effect.no_effect(),
          fn(_) { effect.done() },
        ),
      )
    })
  let provider =
    fixtures.component_with_effect([], [fixtures.key("ns/p")], p_iter)
  let #(env_state, staged) =
    kernel_step.step(env.empty(), protocol.Insert(provider_id, provider), 20)
  let token = run_effect_token(staged)
  let assert Ok(x_table) =
    values.verify([fixtures.key("ns/x")], fixtures.table([#("ns/x", "x1")]))
  let bad_delta =
    changes.delta(x_table, [
      #(fixtures.key("ns/bad"), fixtures.entry("bad")),
    ])
  let x_iter =
    effect.from_fn(fn() {
      Some(effect.Yield(bad_delta, effect.no_effect(), fn(_) { effect.done() }))
    })
  let peer =
    fixtures.component_with_effect(
      [fixtures.key("ns/p")],
      [fixtures.key("ns/x")],
      x_iter,
    )
  let assert Ok(env_state) = operations.insert(env_state, peer_id, peer)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      provider_id,
      token,
      Ok(dynamic.string("done")),
      kernel_step.Land,
      20,
    )
  assert actions
    == [
      protocol.ExposeService(fixtures.key("ns/p"), provider_id),
      protocol.StopComponent(peer_id),
      protocol.Reject(protocol.UndeclaredDependencyKey(
        peer_id,
        fixtures.key("ns/bad"),
      )),
    ]
  let provider_after = active_instance(after, provider_id)
  assert provider_after.data.outcome == None
  let #(undo_stack, _) = active_parts(provider_after)
  assert list.any(undo_stack, fn(undo) {
    case undo {
      changes.Custom(_) -> True
      _ -> False
    }
  })
  let peer_after = inactive_instance(after, peer_id)
  assert case peer_after.data.outcome {
    Some(reason) -> string.contains(reason, "ns/bad")
    None -> False
  }
  assert consistency.inconsistencies(after) == []
  let #(_, retire_actions) =
    driver.step(after, protocol.Retire(provider_id), 20)
  assert run_custom_ids(retire_actions) == [provider_id]
  assert list.any(retire_actions, fn(action) {
    action == protocol.StopComponent(provider_id)
  })
}

pub fn rollback_failure_keeps_remaining_undo_custom_child_and_provider_errors_test() {
  let provider_id = fixtures.id("D")
  let consumer_id = fixtures.id("C")
  let child_id = fixtures.id("K")
  let assert Ok(d1) =
    values.verify([fixtures.key("ns/d")], fixtures.table([#("ns/d", "d1")]))
  let provider =
    fixtures.component([], [fixtures.key("ns/d")], [
      fixtures.table([#("ns/d", "d0")]),
    ])
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(provider_id, provider), 20)
  let assert Ok(env_state) = env.set_service_table(env_state, provider_id, d1)
  let child =
    instance.new([], [], effect.done(), instance.Child(consumer_id), "child")
  let env_state = env.put_inactive(env_state, child_id, child)
  let assert Ok(c_table) =
    values.verify([fixtures.key("ns/c")], fixtures.table([#("ns/c", "c1")]))
  let committed =
    values.empty_providers()
    |> dict.insert(fixtures.key("ns/d"), provider_id)
    |> dict.insert(fixtures.key("ns/missing1"), fixtures.id("missing-1"))
    |> dict.insert(fixtures.key("ns/missing2"), fixtures.id("missing-2"))
  let pending =
    instance.PendingStep(
      token: 7,
      delta: changes.table_only(c_table),
      effect: effect.no_effect(),
      next: fn(_) { effect.done() },
      landing: False,
    )
  let base =
    instance.new(
      [
        fixtures.key("ns/d"),
        fixtures.key("ns/missing1"),
        fixtures.key("ns/missing2"),
      ],
      [fixtures.key("ns/c")],
      effect.done(),
      instance.Root,
      "c",
    )
  let loading = case base {
    instance.Instance(data, _) ->
      instance.Instance(
        data,
        instance.Loading(
          remaining: effect.done(),
          undo: [
            changes.Custom(fn() {
              panic as "kernel must not execute newest custom"
            }),
            changes.RestoreDependency(
              fixtures.key("ns/missing1"),
              fixtures.entry("m1"),
            ),
            changes.RestoreDependency(
              fixtures.key("ns/d"),
              fixtures.entry("d0"),
            ),
            changes.Custom(fn() {
              panic as "kernel must not execute middle custom"
            }),
            changes.RestoreDependency(
              fixtures.key("ns/missing2"),
              fixtures.entry("m2"),
            ),
            changes.RetireInstance(child_id),
            changes.Custom(fn() {
              panic as "kernel must not execute oldest custom"
            }),
            changes.Withdraw(fixtures.key("ns/c")),
          ],
          committed: committed,
          steps: 1,
          pending: Some(pending),
        ),
      )
  }
  let env_state = env.put_loading(env_state, consumer_id, loading)
  let assert Ok(env_state) =
    env.set_service_table(env_state, consumer_id, c_table)
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      consumer_id,
      7,
      Error("timeout"),
      kernel_step.Land,
      20,
    )
  assert case actions {
    [
      protocol.RunCustom(first_id, _),
      protocol.RunCustom(second_id, _),
      protocol.RunCustom(third_id, _),
      protocol.StopComponent(stop_id),
      protocol.Reject(protocol.RollbackFailed(
        first_fail_id,
        protocol.FailureReason("timeout"),
        protocol.UnboundDependency(first_fail_consumer, missing1),
      )),
      protocol.Reject(protocol.RollbackFailed(
        second_fail_id,
        protocol.FailureReason("timeout"),
        protocol.UnboundDependency(second_fail_consumer, missing2),
      )),
    ] ->
      first_id == consumer_id
      && second_id == consumer_id
      && third_id == consumer_id
      && stop_id == consumer_id
      && first_fail_id == consumer_id
      && first_fail_consumer == consumer_id
      && missing1 == fixtures.key("ns/missing1")
      && second_fail_id == consumer_id
      && second_fail_consumer == consumer_id
      && missing2 == fixtures.key("ns/missing2")
    _ -> False
  }
  let inactive = inactive_instance(after, consumer_id)
  assert inactive.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  let provider_after = active_instance(after, provider_id)
  assert fixtures.read_table(values.to_raw(provider_after.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  let child_after = inactive_instance(after, child_id)
  assert child_after.data.retired
  assert consistency.inconsistencies(after) == []
}

pub fn resume_on_non_loading_instance_is_not_awaiting_test() {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("C"),
        fixtures.simple_component([], fixtures.key("ns/c"), "c-value"),
      ),
      20,
    )
  let #(after, actions) =
    kernel_step.resume_effect_with(
      env_state,
      fixtures.id("C"),
      0,
      Ok(dynamic.string("r")),
      kernel_step.Land,
      20,
    )
  assert actions == [protocol.Reject(protocol.NotAwaiting(fixtures.id("C")))]
  let c_instance = active_instance(after, fixtures.id("C"))
  assert fixtures.read_table(values.to_raw(c_instance.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c-value")]))
}
