import cane/kernel/env
import cane/kernel/instance.{
  type Instance, type Loading, active_parts, loading_parts, unloading_parts,
}
import cane/kernel/invariant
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
import support/fixtures

fn insert(
  env_state: env.Env,
  raw_name: String,
  component: Component,
) -> #(env.Env, List(protocol.Action)) {
  step.step(env_state, protocol.Insert(fixtures.name(raw_name), component), 80)
}

fn active_providers(env_state: env.Env, raw_name: String) -> values.Providers {
  let assert Ok(instance) = dict.get(env_state.active, fixtures.name(raw_name))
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
        Ok(identity.name_to_string(provider))
      _ -> Error(Nil)
    }
  })
}

fn stop_positions(actions: List(protocol.Action)) -> List(String) {
  list.filter_map(actions, fn(act) {
    case act {
      protocol.StopComponent(name) -> Ok(identity.name_to_string(name))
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
  assert dict.has_key(env_state.inactive, fixtures.name("A"))
  assert query.required_providers(env_state, fixtures.name("A")) == Ok(None)
  let #(env_state, actions_b) = insert(env_state, "B", component_b)
  assert actions_b == []
  let #(env_state, actions_c) = insert(env_state, "C", component_c)
  assert actions_c == []
  assert query.is_settled(env_state)
  let #(env_state, actions_d) = insert(env_state, "D", component_d)
  assert dict.has_key(env_state.active, fixtures.name("D"))
  assert dict.has_key(env_state.active, fixtures.name("B"))
  assert dict.has_key(env_state.active, fixtures.name("C"))
  assert dict.has_key(env_state.active, fixtures.name("A"))
  assert expose_positions(actions_d) == ["D", "B", "C", "A"]
  assert query.visible_services(env_state)
    == fixtures.table([
      #("ns/d", "d-value"),
      #("ns/b", "b-value"),
      #("ns/c", "c-value"),
      #("ns/a", "a-value"),
    ])
  assert values.get(active_providers(env_state, "B"), fixtures.key("ns/d"))
    == Ok(fixtures.name("D"))
  assert values.get(active_providers(env_state, "A"), fixtures.key("ns/b"))
    == Ok(fixtures.name("B"))
  assert values.get(active_providers(env_state, "A"), fixtures.key("ns/c"))
    == Ok(fixtures.name("C"))
  assert query.is_settled(env_state)
  assert invariant.violations(env_state) == []
}

pub fn retire_provider_unloads_consumers_first_test() {
  let env_state = active_graph()
  let #(env_state, actions) =
    step.step(env_state, protocol.Retire(fixtures.name("D")), 120)
  assert stop_positions(actions) == ["A", "B", "C", "D"]
  assert dict.has_key(env_state.inactive, fixtures.name("A"))
  assert dict.has_key(env_state.inactive, fixtures.name("B"))
  assert dict.has_key(env_state.inactive, fixtures.name("C"))
  assert dict.has_key(env_state.inactive, fixtures.name("D"))
  assert dict.is_empty(query.visible_services(env_state))
  assert query.is_settled(env_state)
  assert invariant.violations(env_state) == []
  let assert Ok(d) = dict.get(env_state.inactive, fixtures.name("D"))
  assert d.data.retired
  let assert Ok(a) = dict.get(env_state.inactive, fixtures.name("A"))
  assert !a.data.retired
}

pub fn remove_requires_inactive_and_retired_test() {
  let env_state = active_graph()
  assert operations.remove(env_state, fixtures.name("A"))
    == Error(protocol.NotInactive(fixtures.name("A")))
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.name("A")), 80)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.name("A"))
  assert !env.has_name(env_state, fixtures.name("A"))
  assert operations.remove(env_state, fixtures.name("missing"))
    == Error(protocol.UnknownInstance(fixtures.name("missing")))
}

pub fn failure_records_reason_and_does_not_retry_test() {
  let failing = fixtures.failing_component([], fixtures.keys(["ns/f"]), "boom")
  let #(env_state, actions) = insert(env.empty(), "F", failing)
  assert expose_positions(actions) == []
  let assert Ok(instance) = dict.get(env_state.inactive, fixtures.name("F"))
  assert instance.data.failure == Some("boom")
  assert changes.table(instance.data.bindings) == dict.new()
  assert query.is_settled(env_state)
  let #(env_state, _) =
    step.step(env_state, protocol.Retire(fixtures.name("F")), 20)
  let assert Ok(env_state) = operations.remove(env_state, fixtures.name("F"))
  assert !env.has_name(env_state, fixtures.name("F"))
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
    operations.insert(env_state, fixtures.name("B"), consumer)
  let assert Ok(b_inactive) = dict.get(env_state.inactive, fixtures.name("B"))
  let assert Ok(env_state) =
    operations.start_loading(env_state, fixtures.name("B"), b_inactive)
  let assert Ok(b_loading) = dict.get(env_state.loading, fixtures.name("B"))
  let assert Ok(env_state) = operations.retire(env_state, fixtures.name("D"))
  let assert Ok(d_active) = dict.get(env_state.active, fixtures.name("D"))
  let assert Ok(#(env_state, _)) =
    operations.stop_providing(env_state, fixtures.name("D"), d_active)
  #(env_state, b_loading)
}

pub fn interrupt_loading_abort_keeps_state_test() {
  let #(env_state, b_loading) = loading_consumer_with_changed_target()
  let assert Ok(env_state) =
    operations.abort_loading(env_state, fixtures.name("B"), b_loading)
  let assert Ok(unloading) = dict.get(env_state.unloading, fixtures.name("B"))
  let #(undo_stack, _) = unloading_parts(unloading)
  assert undo_stack == []
  assert dict.is_empty(changes.table(unloading.data.bindings))
}

pub fn interrupt_loading_land_keeps_step_for_rollback_test() {
  let #(env_state, b_loading) = loading_consumer_with_changed_target()
  let #(remaining, _, required) = loading_parts(b_loading)
  let assert Ok(ctx) =
    query.context_for(env_state, fixtures.name("B"), required)
  let assert Some(effect.Yield(update, undo, _)) = effect.next(remaining, ctx)
  let assert Ok(env_state) =
    operations.interrupt_loading(
      env_state,
      fixtures.name("B"),
      b_loading,
      Some(#(update, undo)),
    )
  let assert Ok(unloading) = dict.get(env_state.unloading, fixtures.name("B"))
  let #(undo_stack, _) = unloading_parts(unloading)
  assert undo_stack == [undo]
  assert changes.table(unloading.data.bindings)
    == fixtures.table([#("ns/b", "b1")])
  let assert Ok(#(env_state, actions)) =
    operations.finish_unloading(env_state, fixtures.name("B"), unloading)
  let assert Ok(inactive) = dict.get(env_state.inactive, fixtures.name("B"))
  assert dict.is_empty(changes.table(inactive.data.bindings))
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
    |> env.put_inactive(fixtures.name("first"), first)
    |> env.put_inactive(fixtures.name("second"), second)
  assert list.any(invariant.violations(env_state), fn(violation) {
    case violation {
      invariant.ProvisionOverlap(_, _, key) -> key == fixtures.key("ns/x")
      _ -> False
    }
  })
}
