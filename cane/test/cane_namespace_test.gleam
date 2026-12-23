import cane/kernel/env.{type Env, ActiveEntry, InactiveEntry}
import cane/kernel/instance
import cane/kernel/operations
import cane/kernel/query
import cane/model/effect.{type Component}
import cane/model/identity.{type InstanceId, id_namespace}
import cane/model/protocol
import gleam/list
import gleam/option.{None, Some}
import support/consistency
import support/driver
import support/fixtures

fn insert(
  env_state: Env,
  id: InstanceId,
  component: Component,
) -> #(Env, List(protocol.Action)) {
  driver.step(env_state, protocol.Insert(id, component), 80)
}

fn has_reject(actions: List(protocol.Action)) -> Bool {
  list.any(actions, fn(action) {
    case action {
      protocol.Reject(_) -> True
      _ -> False
    }
  })
}

pub fn different_namespaces_provide_same_key_test() {
  let alpha_id = fixtures.id_in("alpha", "provider")
  let beta_id = fixtures.id_in("beta", "provider")
  let key = fixtures.key("ns/shared")
  let #(env_state, actions_alpha) =
    insert(
      env.empty(),
      alpha_id,
      fixtures.simple_component([], key, "alpha-value"),
    )
  let #(env_state, actions_beta) =
    insert(env_state, beta_id, fixtures.simple_component([], key, "beta-value"))
  assert !has_reject(actions_alpha)
  assert !has_reject(actions_beta)
  assert case env.find(env_state, alpha_id) {
    Some(ActiveEntry(_)) -> True
    _ -> False
  }
  assert case env.find(env_state, beta_id) {
    Some(ActiveEntry(_)) -> True
    _ -> False
  }
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("alpha"),
    ))
    == fixtures.read_table(fixtures.table([#("ns/shared", "alpha-value")]))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("beta"),
    ))
    == fixtures.read_table(fixtures.table([#("ns/shared", "beta-value")]))
  assert consistency.inconsistencies(env_state) == []
}

pub fn same_name_instances_coexist_across_namespaces_test() {
  let alpha_id = fixtures.id_in("alpha", "worker")
  let beta_id = fixtures.id_in("beta", "worker")
  let #(env_state, _) =
    insert(
      env.empty(),
      alpha_id,
      fixtures.simple_component([], fixtures.key("ns/a"), "a-value"),
    )
  let #(env_state, _) =
    insert(
      env_state,
      beta_id,
      fixtures.simple_component([], fixtures.key("ns/b"), "b-value"),
    )
  assert env.has_instance(env_state, alpha_id)
  assert env.has_instance(env_state, beta_id)
  assert query.provider_of(
      env_state,
      fixtures.namespace("alpha"),
      fixtures.key("ns/a"),
    )
    == Some(alpha_id)
  assert query.provider_of(
      env_state,
      fixtures.namespace("beta"),
      fixtures.key("ns/b"),
    )
    == Some(beta_id)
  assert query.provider_of(
      env_state,
      fixtures.namespace("alpha"),
      fixtures.key("ns/b"),
    )
    == None
  assert consistency.inconsistencies(env_state) == []
}

pub fn keys_do_not_fall_back_to_global_root_test() {
  let root_id = fixtures.id("root-provider")
  let alpha_id = fixtures.id_in("alpha", "consumer")
  let key = fixtures.key("ns/d")
  let #(env_state, _) =
    insert(
      env.empty(),
      root_id,
      fixtures.simple_component([], key, "root-value"),
    )
  let #(env_state, _) =
    insert(
      env_state,
      alpha_id,
      fixtures.simple_component([key], fixtures.key("ns/c"), "alpha-value"),
    )
  assert query.deps_satisfied(env_state, fixtures.global(), [key])
  assert !query.deps_satisfied(env_state, fixtures.namespace("alpha"), [key])
  assert query.required_providers(env_state, alpha_id) == Ok(None)
  assert case env.find(env_state, alpha_id) {
    Some(InactiveEntry(_)) -> True
    _ -> False
  }
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "root-value")]))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("alpha"),
    ))
    == fixtures.read_table(fixtures.empty_table())
  assert consistency.inconsistencies(env_state) == []
}

pub fn self_dependency_is_rejected_test() {
  let id = fixtures.id_in("alpha", "self")
  let key = fixtures.key("ns/self")
  let component = fixtures.simple_component([key], key, "self-value")
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(id, component), 20)
  assert actions == [protocol.Reject(protocol.SelfDependency(id, key))]
  assert !env.has_instance(env_state, id)
}

pub fn dependency_cycle_is_rejected_test() {
  let a_id = fixtures.id_in("alpha", "A")
  let b_id = fixtures.id_in("alpha", "B")
  let key_a = fixtures.key("ns/a")
  let key_b = fixtures.key("ns/b")
  let component_a = fixtures.simple_component([key_b], key_a, "a-value")
  let #(env_state, _) = insert(env.empty(), a_id, component_a)
  assert env.has_instance(env_state, a_id)
  let component_b = fixtures.simple_component([key_a], key_b, "b-value")
  let #(env_state, actions) =
    driver.step(env_state, protocol.Insert(b_id, component_b), 20)
  assert actions == [protocol.Reject(protocol.DependencyCycle(b_id, key_a))]
  assert !env.has_instance(env_state, b_id)
  assert env.has_instance(env_state, a_id)
  assert consistency.inconsistencies(env_state) == []
}

pub fn consistency_scopes_overlap_by_namespace_test() {
  let alpha_first = fixtures.id_in("alpha", "first")
  let beta_first = fixtures.id_in("beta", "first")
  let alpha_second = fixtures.id_in("alpha", "second")
  let key = fixtures.key("ns/x")
  let first = instance.new([], [key], effect.done(), instance.Root, "first")
  let second = instance.new([], [key], effect.done(), instance.Root, "second")
  let env_state =
    env.empty()
    |> env.put_inactive(alpha_first, first)
    |> env.put_inactive(beta_first, second)
  assert consistency.inconsistencies(env_state) == []
  let overlapping =
    env_state
    |> env.put_inactive(
      alpha_second,
      instance.new([], [key], effect.done(), instance.Root, "duplicate"),
    )
  assert list.any(consistency.inconsistencies(overlapping), fn(violation) {
    case violation {
      consistency.DuplicateProvider(left, right, found) ->
        found == key && left == alpha_first && right == alpha_second
      _ -> False
    }
  })
}

pub fn duplicate_provider_in_same_namespace_is_rejected_test() {
  let first_id = fixtures.id_in("alpha", "first")
  let second_id = fixtures.id_in("alpha", "second")
  let key = fixtures.key("ns/taken")
  let #(env_state, _) =
    insert(
      env.empty(),
      first_id,
      fixtures.simple_component([], key, "first-value"),
    )
  let #(env_state, actions) =
    driver.step(
      env_state,
      protocol.Insert(
        second_id,
        fixtures.simple_component([], key, "second-value"),
      ),
      20,
    )
  assert actions == [protocol.Reject(protocol.DuplicateProvider(key, first_id))]
  assert env.has_instance(env_state, first_id)
  assert !env.has_instance(env_state, second_id)
  assert consistency.inconsistencies(env_state) == []
}

pub fn duplicate_name_in_same_namespace_is_rejected_test() {
  let id = fixtures.id_in("alpha", "worker")
  let original_key = fixtures.key("ns/original")
  let replacement_key = fixtures.key("ns/replacement")
  let #(env_state, _) =
    insert(
      env.empty(),
      id,
      fixtures.simple_component([], original_key, "original-value"),
    )
  let #(env_state, actions) =
    driver.step(
      env_state,
      protocol.Insert(
        id,
        fixtures.simple_component([], replacement_key, "replacement-value"),
      ),
      20,
    )
  assert actions == [protocol.Reject(protocol.DuplicateName(id))]
  assert env.has_instance(env_state, id)
  assert query.provider_of(env_state, fixtures.namespace("alpha"), original_key)
    == Some(id)
  assert query.provider_of(
      env_state,
      fixtures.namespace("alpha"),
      replacement_key,
    )
    == None
  assert consistency.inconsistencies(env_state) == []
}

pub fn instantiate_places_child_in_parent_namespace_test() {
  let parent_id = fixtures.id_in("alpha", "parent")
  let child_component =
    fixtures.simple_component([], fixtures.key("ns/child"), "child-value")
  let parent_iter =
    effect.from_fn(fn() {
      Some(effect.Instantiate(child_component, fn(_id) { effect.done() }))
    })
  let parent =
    fixtures.component_with_effect([], [fixtures.key("ns/parent")], parent_iter)
  let #(env_state, _) = insert(env.empty(), parent_id, parent)
  let child_id =
    identity.instance_id(fixtures.namespace("alpha"), identity.generated(0))
  assert id_namespace(child_id) == fixtures.namespace("alpha")
  assert env.has_instance(env_state, child_id)
  assert env.has_instance(env_state, parent_id)
  assert env.node(env_state, fixtures.namespace("alpha")).next_generated == 1
  assert env.node(env_state, fixtures.global()).next_generated == 0
}

pub fn insert_anonymous_places_instance_in_given_namespace_test() {
  let component =
    fixtures.simple_component([], fixtures.key("ns/anon"), "anon-value")
  let assert Ok(#(after_insert, id)) =
    operations.insert_anonymous(
      env.empty(),
      fixtures.namespace("alpha"),
      component,
    )
  assert id_namespace(id) == fixtures.namespace("alpha")
  assert env.has_instance(after_insert, id)
  assert env.node(after_insert, fixtures.namespace("alpha")).next_generated == 1
  assert env.node(after_insert, fixtures.global()).next_generated == 0
}

pub fn insert_child_across_namespaces_is_rejected_test() {
  let parent_id = fixtures.id_in("alpha", "parent")
  let child_id = fixtures.id_in("beta", "child")
  let #(env_state, _) =
    insert(
      env.empty(),
      parent_id,
      fixtures.simple_component([], fixtures.key("ns/parent"), "parent-value"),
    )
  let result =
    operations.insert_child(
      env_state,
      child_id,
      parent_id,
      fixtures.simple_component([], fixtures.key("ns/child"), "child-value"),
    )
  let assert Error(protocol.UnknownInstance(got_parent)) = result
  assert got_parent == parent_id
}

pub fn anonymous_names_are_scoped_per_namespace_test() {
  let #(after_alpha, alpha_name) =
    env.next_name(env.empty(), fixtures.namespace("alpha"))
  let #(after_beta, beta_name) =
    env.next_name(after_alpha, fixtures.namespace("beta"))
  assert alpha_name == beta_name
  assert env.node(after_beta, fixtures.namespace("alpha")).next_generated == 1
  assert env.node(after_beta, fixtures.namespace("beta")).next_generated == 1
  assert env.node(after_beta, fixtures.global()).next_generated == 0
}
