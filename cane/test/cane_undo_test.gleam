import cane/kernel/env.{type Env, ActiveEntry, InactiveEntry}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, active_parts,
}
import cane/kernel/operations
import cane/kernel/query
import cane/model/changes
import cane/model/effect
import cane/model/identity
import cane/model/protocol
import cane/model/values
import gleam/dict
import gleam/list
import gleam/option.{Some}
import support/consistency
import support/driver
import support/fixtures

type CustomStep =
  #(
    values.RawServiceTable,
    List(#(identity.ServiceKey, values.ServiceEntry)),
    fn() -> Nil,
  )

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

fn custom_effect(
  provides: List(identity.ServiceKey),
  steps: List(CustomStep),
) -> effect.Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let assert Ok(service_table) = values.verify(provides, head.0)
      let step = changes.delta_with_custom(service_table, head.1, head.2)
      effect.from_fn(fn() {
        Some(
          effect.Yield(step, effect.no_effect(), fn(_) {
            custom_effect(provides, rest)
          }),
        )
      })
    }
  }
}

fn custom_component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(CustomStep),
) -> effect.Component {
  fixtures.component_with_effect(deps, provides, custom_effect(provides, steps))
}

fn run_custom_and_stop(
  actions: List(protocol.Action),
) -> List(protocol.Action) {
  list.filter(actions, fn(action) {
    case action {
      protocol.RunCustom(_, _) -> True
      protocol.StopComponent(_) -> True
      _ -> False
    }
  })
}

pub fn single_step_multi_key_unload_restores_previous_table_test() {
  let a = fixtures.key("ns/a")
  let b = fixtures.key("ns/b")
  let c = fixtures.key("ns/c")
  let provides = [a, b, c]
  let instance_id = fixtures.id("C")
  let component =
    fixtures.component([], provides, [
      fixtures.table([#("ns/a", "a1"), #("ns/c", "c1")]),
    ])
  let assert Ok(env_state) =
    operations.insert(env.empty(), instance_id, component)
  let previous_table = fixtures.table([#("ns/a", "a0"), #("ns/b", "b0")])
  let assert Ok(previous) = values.verify(provides, previous_table)
  let assert Ok(env_state) =
    env.set_service_table(env_state, instance_id, previous)
  let other_id = fixtures.id("other")
  let other_component =
    fixtures.simple_component([], fixtures.key("ns/other"), "other-value")
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(other_id, other_component), 80)
  let #(undo_stack, _) = active_parts(active_instance(env_state, instance_id))
  assert case undo_stack {
    [
      changes.Restore(restored_a, old_a),
      changes.Restore(restored_b, old_b),
      changes.Withdraw(withdrawn_c),
    ] ->
      restored_a == a
      && fixtures.read(old_a) == fixtures.value("a0")
      && restored_b == b
      && fixtures.read(old_b) == fixtures.value("b0")
      && withdrawn_c == c
    _ -> False
  }
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(instance_id), 120)
  let inactive = inactive_instance(env_state, instance_id)
  assert fixtures.read_table(values.to_raw(inactive.data.service_table))
    == fixtures.read_table(previous_table)
  assert consistency.inconsistencies(env_state) == []
}

pub fn multi_key_step_undo_restores_own_table_test() {
  let a = fixtures.key("ns/a")
  let b = fixtures.key("ns/b")
  let c = fixtures.key("ns/c")
  let provides = [a, b, c]
  let instance_id = fixtures.id("C")
  let component =
    fixtures.component([], provides, [
      fixtures.table([#("ns/a", "a0"), #("ns/b", "b0")]),
      fixtures.table([#("ns/a", "a1"), #("ns/c", "c1")]),
    ])
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(instance_id, component), 80)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/a", "a1"), #("ns/c", "c1")]))
  let #(undo_stack, _) = active_parts(active_instance(env_state, instance_id))
  assert case undo_stack {
    [
      changes.Restore(first_key, first_old),
      changes.Restore(second_key, second_old),
      changes.Withdraw(added_key),
      changes.Withdraw(first_step_a),
      changes.Withdraw(first_step_b),
    ] ->
      first_key == a
      && fixtures.read(first_old) == fixtures.value("a0")
      && second_key == b
      && fixtures.read(second_old) == fixtures.value("b0")
      && added_key == c
      && first_step_a == a
      && first_step_b == b
    _ -> False
  }
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(instance_id), 120)
  let inactive = inactive_instance(env_state, instance_id)
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert dict.is_empty(query.visible_services(env_state, fixtures.global()))
  assert consistency.inconsistencies(env_state) == []
}

pub fn dependency_write_undo_restores_provider_entry_test() {
  let d = fixtures.key("ns/d")
  let keep = fixtures.key("ns/keep")
  let c = fixtures.key("ns/c")
  let provider_id = fixtures.id("D")
  let consumer_id = fixtures.id("C")
  let provider =
    fixtures.component([], [d, keep], [
      fixtures.table([#("ns/d", "d0"), #("ns/keep", "keep0")]),
    ])
  let consumer =
    fixtures.component_with_deltas([d], [c], [
      #(fixtures.table([#("ns/c", "c1")]), [#(d, fixtures.entry("d1"))]),
    ])
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(provider_id, provider), 80)
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(consumer_id, consumer), 80)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d", "d1"),
        #("ns/keep", "keep0"),
        #("ns/c", "c1"),
      ]),
    )
  let #(undo_stack, _) = active_parts(active_instance(env_state, consumer_id))
  assert case undo_stack {
    [changes.Withdraw(own_key), changes.RestoreDependency(dep_key, old_entry)] ->
      own_key == c
      && dep_key == d
      && fixtures.read(old_entry) == fixtures.value("d0")
    _ -> False
  }
  let #(env_state, _) =
    driver.step(env_state, protocol.Retire(consumer_id), 120)
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([#("ns/d", "d0"), #("ns/keep", "keep0")]),
    )
  let inactive = inactive_instance(env_state, consumer_id)
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert consistency.inconsistencies(env_state) == []
}

pub fn undo_stack_has_only_derived_items_and_custom_test() {
  let d = fixtures.key("ns/d")
  let c = fixtures.key("ns/c")
  let provider_id = fixtures.id("D")
  let consumer_id = fixtures.id("C")
  let provider = fixtures.simple_component([], d, "d0")
  let custom_callback = fn() {
    panic as "custom undo must not run during unload"
  }
  let consumer =
    custom_component([d], [c], [
      #(
        fixtures.table([#("ns/c", "c1")]),
        [#(d, fixtures.entry("d1"))],
        custom_callback,
      ),
    ])
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(provider_id, provider), 80)
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(consumer_id, consumer), 80)
  let #(undo_stack, _) = active_parts(active_instance(env_state, consumer_id))
  assert case undo_stack {
    [
      changes.Withdraw(own_key),
      changes.RestoreDependency(dep_key, old_entry),
      changes.Custom(_),
    ] ->
      own_key == c
      && dep_key == d
      && fixtures.read(old_entry) == fixtures.value("d0")
    _ -> False
  }
  let #(env_state, actions) =
    driver.step(env_state, protocol.Retire(consumer_id), 120)
  assert case run_custom_and_stop(actions) {
    [protocol.RunCustom(run_id, _), protocol.StopComponent(stop_id)] ->
      run_id == consumer_id && stop_id == consumer_id
    _ -> False
  }
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d0")]))
  let inactive = inactive_instance(env_state, consumer_id)
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert consistency.inconsistencies(env_state) == []
}

pub fn custom_undos_follow_stack_order_test() {
  let c = fixtures.key("ns/c")
  let consumer_id = fixtures.id("C")
  let consumer =
    custom_component([], [c], [
      #(fixtures.table([#("ns/c", "c1")]), [], fn() { Nil }),
      #(fixtures.table([#("ns/c", "c2")]), [], fn() { Nil }),
    ])
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(consumer_id, consumer), 80)
  let #(undo_stack, _) = active_parts(active_instance(env_state, consumer_id))
  assert case undo_stack {
    [
      changes.Restore(restored_key, old_entry),
      changes.Custom(_),
      changes.Withdraw(withdrawn_key),
      changes.Custom(_),
    ] ->
      restored_key == c
      && withdrawn_key == c
      && fixtures.read(old_entry) == fixtures.value("c1")
    _ -> False
  }
  let #(env_state, actions) =
    driver.step(env_state, protocol.Retire(consumer_id), 120)
  assert case run_custom_and_stop(actions) {
    [
      protocol.RunCustom(first_id, _),
      protocol.RunCustom(second_id, _),
      protocol.StopComponent(stop_id),
    ] ->
      first_id == consumer_id
      && second_id == consumer_id
      && stop_id == consumer_id
    _ -> False
  }
  let inactive = inactive_instance(env_state, consumer_id)
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert dict.is_empty(query.visible_services(env_state, fixtures.global()))
  assert consistency.inconsistencies(env_state) == []
}
