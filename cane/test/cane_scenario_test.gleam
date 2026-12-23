import cane/kernel/env.{ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type Loading, type Unloading, Child,
  active_parts, loading_parts, unloading_parts,
}
import cane/kernel/operations
import cane/kernel/query
import cane/kernel/step
import cane/model/changes
import cane/model/effect.{type Component}
import cane/model/identity
import cane/model/protocol
import cane/model/values
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import support/consistency
import support/fixtures

fn insert(
  env_state: env.Env,
  raw_name: String,
  component: Component,
) -> #(env.Env, List(protocol.Action)) {
  step.step(env_state, protocol.Insert(fixtures.id(raw_name), component), 80)
}

fn inactive_instance(
  env_state: env.Env,
  id: identity.InstanceId,
) -> Instance(Inactive) {
  let assert Some(InactiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn loading_instance(
  env_state: env.Env,
  id: identity.InstanceId,
) -> Instance(Loading) {
  let assert Some(LoadingEntry(instance)) = env.find(env_state, id)
  instance
}

fn active_instance(
  env_state: env.Env,
  id: identity.InstanceId,
) -> Instance(Active) {
  let assert Some(ActiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn unloading_instance(
  env_state: env.Env,
  id: identity.InstanceId,
) -> Instance(Unloading) {
  let assert Some(UnloadingEntry(instance)) = env.find(env_state, id)
  instance
}

fn active_providers(env_state: env.Env, raw_name: String) -> values.Providers {
  let instance = active_instance(env_state, fixtures.id(raw_name))
  let #(_, required) = active_parts(instance)
  required
}

fn active_graph() -> env.Env {
  let component_d =
    fixtures.simple_component([], fixtures.key("ns/d"), "d-value")
  let component_b =
    fixtures.simple_component(
      [fixtures.key("ns/d")],
      fixtures.key("ns/b"),
      "b-value",
    )
  let component_c =
    fixtures.simple_component(
      [fixtures.key("ns/d")],
      fixtures.key("ns/c"),
      "c-value",
    )
  let component_a =
    fixtures.simple_component(
      fixtures.keys(["ns/b", "ns/c"]),
      fixtures.key("ns/a"),
      "a-value",
    )
  let #(env_state, _) = insert(env.empty(), "A", component_a)
  let #(env_state, _) = insert(env_state, "B", component_b)
  let #(env_state, _) = insert(env_state, "C", component_c)
  let #(env_state, _) = insert(env_state, "D", component_d)
  env_state
}

fn expose_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(act) {
    case act {
      protocol.ExposeService(_, provider) ->
        Ok(
          identity.id_name(provider)
          |> identity.name_to_string,
        )
      _ -> Error(Nil)
    }
  })
}

fn stop_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(act) {
    case act {
      protocol.StopComponent(id) ->
        Ok(
          identity.id_name(id)
          |> identity.name_to_string,
        )
      _ -> Error(Nil)
    }
  })
}

pub fn dependency_graph_loads_in_order_test() {
  let component_a =
    fixtures.simple_component(
      fixtures.keys(["ns/b", "ns/c"]),
      fixtures.key("ns/a"),
      "a-value",
    )
  let component_b =
    fixtures.simple_component(
      [fixtures.key("ns/d")],
      fixtures.key("ns/b"),
      "b-value",
    )
  let component_c =
    fixtures.simple_component(
      [fixtures.key("ns/d")],
      fixtures.key("ns/c"),
      "c-value",
    )
  let component_d =
    fixtures.simple_component([], fixtures.key("ns/d"), "d-value")
  let #(env_state, actions_a) = insert(env.empty(), "A", component_a)
  assert actions_a == []
  assert env.has_instance(env_state, fixtures.id("A"))
  assert query.required_providers(env_state, fixtures.id("A")) == Ok(None)
  let #(env_state, actions_b) = insert(env_state, "B", component_b)
  assert actions_b == []
  let #(env_state, actions_c) = insert(env_state, "C", component_c)
  assert actions_c == []
  assert query.is_settled(env_state)
  let #(env_state, actions_d) = insert(env_state, "D", component_d)
  assert env.has_instance(env_state, fixtures.id("D"))
  assert env.has_instance(env_state, fixtures.id("B"))
  assert env.has_instance(env_state, fixtures.id("C"))
  assert env.has_instance(env_state, fixtures.id("A"))
  assert expose_positions(actions_d) == ["D", "B", "C", "A"]
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d", "d-value"),
        #("ns/b", "b-value"),
        #("ns/c", "c-value"),
        #("ns/a", "a-value"),
      ]),
    )
  assert values.get_provider(
      active_providers(env_state, "B"),
      fixtures.key("ns/d"),
    )
    == Ok(fixtures.id("D"))
  assert values.get_provider(
      active_providers(env_state, "A"),
      fixtures.key("ns/b"),
    )
    == Ok(fixtures.id("B"))
  assert values.get_provider(
      active_providers(env_state, "A"),
      fixtures.key("ns/c"),
    )
    == Ok(fixtures.id("C"))
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
}

pub fn retire_provider_unloads_consumers_first_test() {
  let env_state = active_graph()
  let #(env_state, actions) =
    step.step(env_state, protocol.Retire(fixtures.id("D")), 120)
  assert stop_positions(actions) == ["A", "B", "C", "D"]
  assert env.has_instance(env_state, fixtures.id("A"))
  assert env.has_instance(env_state, fixtures.id("B"))
  assert env.has_instance(env_state, fixtures.id("C"))
  assert env.has_instance(env_state, fixtures.id("D"))
  assert dict.is_empty(query.visible_services(env_state, fixtures.global()))
  assert query.is_settled(env_state)
  assert consistency.inconsistencies(env_state) == []
  let d = inactive_instance(env_state, fixtures.id("D"))
  assert d.data.retired
  let a = inactive_instance(env_state, fixtures.id("A"))
  assert !a.data.retired
}

pub fn remove_requires_inactive_and_retired_test() {
  let env_state = active_graph()
  assert operations.remove(env_state, fixtures.id("A"))
    == Error(protocol.NotInactive(fixtures.id("A")))
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.id("A")), 80)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.id("A"))
  assert !env.has_instance(env_state, fixtures.id("A"))
  assert operations.remove(env_state, fixtures.id("missing"))
    == Error(protocol.UnknownInstance(fixtures.id("missing")))
}

pub fn failure_records_reason_and_does_not_retry_test() {
  let failing = fixtures.failing_component([], fixtures.keys(["ns/f"]), "boom")
  let #(env_state, actions) = insert(env.empty(), "F", failing)
  assert expose_positions(actions) == []
  let instance = inactive_instance(env_state, fixtures.id("F"))
  assert instance.data.failure == Some("boom")
  assert dict.is_empty(values.to_raw(instance.data.service_table))
  assert query.is_settled(env_state)
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.id("F")), 20)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.id("F"))
  assert !env.has_instance(env_state, fixtures.id("F"))
}

pub fn insert_child_records_parent_test() {
  let #(env_state, _) =
    insert(
      env.empty(),
      "P",
      fixtures.simple_component([], fixtures.key("ns/p"), "p-value"),
    )
  let child = fixtures.simple_component([], fixtures.key("ns/c"), "c-value")
  let #(env_state, actions) =
    step.step(
      env_state,
      protocol.InsertChild(fixtures.id("C"), fixtures.id("P"), child),
      80,
    )
  assert expose_positions(actions) == ["C"]
  let child_instance = active_instance(env_state, fixtures.id("C"))
  assert child_instance.data.parent == Child(fixtures.id("P"))
  assert operations.insert_child(
      env_state,
      fixtures.id("X"),
      fixtures.id("missing"),
      child,
    )
    == Error(protocol.UnknownInstance(fixtures.id("missing")))
  assert consistency.inconsistencies(env_state) == []
}

fn loading_consumer_with_changed_target() -> #(env.Env, Instance(Loading)) {
  let #(env_state, _) =
    insert(
      env.empty(),
      "D",
      fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
    )
  let consumer =
    fixtures.multi_step_component([fixtures.key("ns/d")], fixtures.key("ns/b"), [
      "b1",
      "b2",
    ])
  let assert Ok(env_state) =
    operations.insert(env_state, fixtures.id("B"), consumer)
  let b_inactive = inactive_instance(env_state, fixtures.id("B"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("B"), b_inactive)
  let b_loading = loading_instance(env_state, fixtures.id("B"))
  let assert Ok(env_state) = operations.retire(env_state, fixtures.id("D"))
  let d_active = active_instance(env_state, fixtures.id("D"))
  let assert Ok(#(env_state, _)) =
    operations.stop_providing(env_state, fixtures.id("D"), d_active)
  #(env_state, b_loading)
}

pub fn interrupt_loading_abort_keeps_state_test() {
  let #(env_state, b_loading) = loading_consumer_with_changed_target()
  let assert Ok(env_state) =
    operations.abort_loading(env_state, fixtures.id("B"), b_loading)
  let unloading = unloading_instance(env_state, fixtures.id("B"))
  let #(undo_stack, _) = unloading_parts(unloading)
  assert undo_stack == []
  assert dict.is_empty(values.to_raw(unloading.data.service_table))
}

pub fn interrupt_loading_land_keeps_step_for_rollback_test() {
  let #(env_state, b_loading) = loading_consumer_with_changed_target()
  let #(remaining, _, required) = loading_parts(b_loading)
  let assert Ok(ctx) = query.context_for(env_state, fixtures.id("B"), required)
  let assert Ok(Some(effect.Yield(delta, undo, _))) =
    effect.next(remaining, ctx)
  let assert Ok(env_state) =
    operations.interrupt_loading(
      env_state,
      fixtures.id("B"),
      b_loading,
      Some(#(delta, undo)),
    )
  let unloading = unloading_instance(env_state, fixtures.id("B"))
  let #(undo_stack, _) = unloading_parts(unloading)
  assert undo_stack == [undo]
  assert fixtures.read_table(values.to_raw(unloading.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/b", "b1")]))
  let assert Ok(#(env_state, actions)) =
    operations.finish_unloading(env_state, fixtures.id("B"), unloading)
  let inactive = inactive_instance(env_state, fixtures.id("B"))
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert list.any(actions, fn(act) {
    case act {
      protocol.RunUndo(_, _) -> True
      _ -> False
    }
  })
}

pub fn invariant_detects_provider_overlap_test() {
  let first =
    instance.new([], [fixtures.key("ns/x")], effect.done(), instance.Root)
  let second =
    instance.new([], [fixtures.key("ns/x")], effect.done(), instance.Root)
  let env_state =
    env.empty()
    |> env.put_inactive(fixtures.id("first"), first)
    |> env.put_inactive(fixtures.id("second"), second)
  assert list.any(consistency.inconsistencies(env_state), fn(violation) {
    case violation {
      consistency.DuplicateProvider(_, _, key) -> key == fixtures.key("ns/x")
      _ -> False
    }
  })
}

pub fn dependency_value_write_and_undo_test() {
  let #(env_state, _) =
    insert(
      env.empty(),
      "D",
      fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
    )
  let consumer =
    fixtures.component_with_deltas(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/c")],
      [
        #(
          fixtures.table([#("ns/c", "c1")]),
          [#(fixtures.key("ns/d"), fixtures.entry("d1"))],
          changes.Withdraw(fixtures.key("ns/c")),
        ),
      ],
    )
  let #(env_state, actions) = insert(env_state, "C", consumer)
  assert expose_positions(actions) == ["C"]
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d", "d1"),
        #("ns/c", "c1"),
      ]),
    )
  let required = active_providers(env_state, "C")
  let assert Ok(ctx) = query.context_for(env_state, fixtures.id("C"), required)
  let assert Some(dep) = effect.dep_entry(ctx, fixtures.key("ns/d"))
  assert fixtures.read(dep) == fixtures.value("d1")
  assert consistency.inconsistencies(env_state) == []
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.id("C")), 80)
  assert env.has_instance(env_state, fixtures.id("C"))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  assert consistency.inconsistencies(env_state) == []
}

pub fn dependency_reads_follow_previous_writes_test() {
  let #(env_state, _) =
    insert(
      env.empty(),
      "D",
      fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
    )
  let provides = [fixtures.key("ns/c")]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let first =
    changes.delta(service_table, [#(fixtures.key("ns/d"), fixtures.entry("d1"))])
  let iter =
    effect.from_fn(fn(_ctx) {
      Some(effect.Yield(
        first,
        changes.Withdraw(fixtures.key("ns/c")),
        effect.from_fn(fn(ctx) {
          let assert Some(found) = effect.dep_entry(ctx, fixtures.key("ns/d"))
          assert fixtures.read(found) == fixtures.value("d1")
          None
        }),
      ))
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  let #(env_state, _) = insert(env_state, "C", consumer)
  assert env.has_instance(env_state, fixtures.id("C"))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d", "d1"),
        #("ns/c", "c1"),
      ]),
    )
  assert consistency.inconsistencies(env_state) == []
}

pub fn instantiate_child_and_retire_cascade_test() {
  let child =
    fixtures.simple_component([], fixtures.key("ns/child"), "child-value")
  let parent_provides = [fixtures.key("ns/p")]
  let parent_iter =
    effect.from_fn(fn(_ctx) {
      Some(
        effect.Instantiate(child, fn(child_id) {
          effect.from_fn(fn(_ctx) {
            let raw =
              identity.id_name(child_id)
              |> identity.name_to_string
            let assert Ok(service_table) =
              values.verify(parent_provides, fixtures.table([#("ns/p", raw)]))
            Some(effect.Yield(
              changes.table_only(service_table),
              changes.Withdraw(fixtures.key("ns/p")),
              effect.done(),
            ))
          })
        }),
      )
    })
  let parent = fixtures.component_with_effect([], parent_provides, parent_iter)
  let #(env_state, _) = insert(env.empty(), "P", parent)
  assert env.has_instance(env_state, fixtures.id("P"))
  let child_id = identity.instance_id(fixtures.global(), identity.generated(0))
  assert env.has_instance(env_state, child_id)
  let child_instance = active_instance(env_state, child_id)
  assert child_instance.data.parent == Child(fixtures.id("P"))
  assert !child_instance.data.retired
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/p", "$0"),
        #("ns/child", "child-value"),
      ]),
    )
  assert consistency.inconsistencies(env_state) == []
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.id("P")), 120)
  assert env.has_instance(env_state, fixtures.id("P"))
  let child_after = inactive_instance(env_state, child_id)
  assert child_after.data.retired
  assert dict.is_empty(query.visible_services(env_state, fixtures.global()))
  assert consistency.inconsistencies(env_state) == []
  assert operations.remove(env_state, fixtures.id("P"))
    == Error(protocol.RemovingWithChildren(fixtures.id("P")))
  let assert Ok(env_state) = operations.remove(env_state, child_id)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.id("P"))
  assert !env.has_instance(env_state, child_id)
  assert !env.has_instance(env_state, fixtures.id("P"))
}

fn loading_instantiation_with_changed_target() -> #(
  env.Env,
  Instance(Loading),
  Component,
) {
  let #(env_state, _) =
    insert(
      env.empty(),
      "D",
      fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
    )
  let child =
    fixtures.simple_component([], fixtures.key("ns/child"), "child-value")
  let parent_iter =
    effect.from_fn(fn(_ctx) {
      Some(effect.Instantiate(child, fn(_id) { effect.done() }))
    })
  let parent =
    fixtures.component_with_effect(
      [fixtures.key("ns/d")],
      [fixtures.key("ns/p")],
      parent_iter,
    )
  let assert Ok(env_state) =
    operations.insert(env_state, fixtures.id("P"), parent)
  let p_inactive = inactive_instance(env_state, fixtures.id("P"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.id("P"), p_inactive)
  let p_loading = loading_instance(env_state, fixtures.id("P"))
  let assert Ok(env_state) = operations.retire(env_state, fixtures.id("D"))
  let d_active = active_instance(env_state, fixtures.id("D"))
  let assert Ok(#(env_state, _)) =
    operations.stop_providing(env_state, fixtures.id("D"), d_active)
  #(env_state, p_loading, child)
}

pub fn interrupt_instantiation_abort_does_not_insert_child_test() {
  let #(env_state, p_loading, _child) =
    loading_instantiation_with_changed_target()
  let assert Ok(env_state) =
    operations.abort_loading(env_state, fixtures.id("P"), p_loading)
  assert env.has_instance(env_state, fixtures.id("P"))
  let child_id = identity.instance_id(fixtures.global(), identity.generated(0))
  assert !env.has_instance(env_state, child_id)
}

pub fn interrupt_instantiation_land_inserts_child_for_retire_test() {
  let #(env_state, p_loading, child) =
    loading_instantiation_with_changed_target()
  let assert Ok(env_state) =
    operations.interrupt_instantiate(
      env_state,
      fixtures.id("P"),
      p_loading,
      child,
    )
  let child_id = identity.instance_id(fixtures.global(), identity.generated(0))
  assert env.has_instance(env_state, child_id)
  let p_unloading = unloading_instance(env_state, fixtures.id("P"))
  let #(undo_stack, _) = unloading_parts(p_unloading)
  assert undo_stack == [changes.RetireInstance(child_id)]
  let assert Ok(#(env_state, _)) =
    operations.finish_unloading(env_state, fixtures.id("P"), p_unloading)
  let child_after = inactive_instance(env_state, child_id)
  assert child_after.data.retired
}

pub fn undeclared_dependency_write_is_rejected_test() {
  let bad =
    fixtures.component_with_deltas([], [fixtures.key("ns/c")], [
      #(
        fixtures.table([#("ns/c", "c1")]),
        [#(fixtures.key("ns/x"), fixtures.entry("x"))],
        changes.Withdraw(fixtures.key("ns/c")),
      ),
    ])
  let #(env_state, actions) =
    step.step(env.empty(), protocol.Insert(fixtures.id("C"), bad), 20)
  assert actions
    == [
      protocol.Reject(protocol.UndeclaredDependencyKey(
        fixtures.id("C"),
        fixtures.key("ns/x"),
      )),
    ]
  assert !env.has_instance(env_state, fixtures.id("C"))
}
