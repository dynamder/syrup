import cane/component
import cane/component/id.{type ComponentId}
import cane/core
import cane/env
import cane/key.{default_namespace}
import cane/protocol
import cane/provider_index.{type DependencyProviders}
import cane/runtime/process
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import support

fn add_provider(
  environment: env.Env,
  name: String,
  key: String,
  value: String,
  handle: component.ComponentHandle,
) -> #(env.Env, ComponentId) {
  support.add_component(
    environment,
    None,
    support.provides_schema(name, [], [#(key, dynamic.string(value))]),
    handle,
  )
}

pub fn conflicting_provider_waits_then_activates_test() -> Nil {
  let assert Ok(handle) = core.start()
  let first_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("first", [], [#("k", dynamic.string("one"))]),
    )
  let second_id =
    support.insert_ok(
      handle,
      None,
      support.provides_schema("second", [], [#("k", dynamic.string("two"))]),
    )

  support.assert_lookup_string(handle, first_id, "k", "one")
  support.assert_lookup_none(handle, second_id, "k")

  support.retire_ok(handle, first_id)
  support.assert_unknown(handle, first_id, "k")
  support.assert_lookup_string(handle, second_id, "k", "two")
  support.settle_stable(handle)
}

pub fn retired_inactive_is_removed_test() -> Nil {
  let assert Ok(handle) = core.start()
  let schema = support.schema_done("waiting", ["missing"], [])
  let id = support.insert_ok(handle, None, schema)
  support.settle_stable(handle)
  support.assert_lookup_none(handle, id, "missing")

  support.retire_ok(handle, id)
  support.settle_stable(handle)
  support.assert_unknown(handle, id, "missing")
}

pub fn dependency_provider_change_stops_loading_and_active_test() -> Nil {
  let env0 = env.new()
  let provider_handle = process.new_ref()
  let loading_handle = process.new_ref()
  let active_handle = process.new_ref()
  let replacement_handle = process.new_ref()
  let #(env1, provider) =
    add_provider(env0, "provider", "k", "v", provider_handle)
  let #(env2, _) = env.plan(env1)
  let env3 = env.activate(env2, provider, ["k"])

  let #(env4, loading_dep) =
    support.add_component(
      env3,
      None,
      support.schema_done("loading", ["k"], []),
      loading_handle,
    )
  let #(env5, _) = env.plan(env4)
  let env6 = env.loading_ack(env5, loading_dep)

  let #(env7, active_dep) =
    support.add_component(
      env6,
      None,
      support.schema_done("active", ["k"], []),
      active_handle,
    )
  let #(env8, _) = env.plan(env7)
  let env9 = env.activate(env8, active_dep, [])

  let env10 = env.enter_unloading(env9, provider, False)
  let #(env11, replacement) =
    add_provider(env10, "replacement", "k", "v2", replacement_handle)
  let env12 = env.activate(env11, replacement, ["k"])

  let assert Ok(replacement_providers) =
    env.current_dependency_providers(env12, loading_dep)
  assert replacement_providers == dict.from_list([#("k", replacement)])
  let #(_, actions) = env.plan(env12)
  let stops =
    list.filter(actions, fn(action: env.Action) -> Bool {
      case action {
        env.StopComponent(_) -> True
        _ -> False
      }
    })
  assert list.length(stops) == 2
}

pub fn published_provider_tracks_active_provider_test() -> Nil {
  let env0 = env.new()
  let provider_handle = process.new_ref()
  let replacement_handle = process.new_ref()
  let #(env1, provider) =
    add_provider(env0, "provider", "k", "v", provider_handle)
  let #(env2, _) = env.plan(env1)
  assert !env.is_published_provider_in(env2, default_namespace(), "k", provider)
  let env3 = env.activate(env2, provider, ["k"])
  assert env.is_published_provider_in(env3, default_namespace(), "k", provider)
  let env4 = env.enter_unloading(env3, provider, False)
  assert !env.is_published_provider_in(env4, default_namespace(), "k", provider)

  let #(env5, replacement) =
    add_provider(env4, "replacement", "k", "v2", replacement_handle)
  assert !env.is_published_provider_in(
    env5,
    default_namespace(),
    "k",
    replacement,
  )
  let env6 = env.activate(env5, replacement, ["k"])
  assert env.is_published_provider_in(
    env6,
    default_namespace(),
    "k",
    replacement,
  )
  assert !env.is_published_provider_in(env6, default_namespace(), "k", provider)
}

pub fn lookup_invalidation_only_touches_involved_components_test() -> Nil {
  let assert [id1, id2, id3] = support.allocate_ids(3)
  assert !env.lookup_touched(id3, id1, Some(id2))
  assert env.lookup_touched(id2, id1, Some(id2))
  assert env.lookup_touched(id1, id1, Some(id2))
  assert env.lookup_touched(id1, id1, None)
  assert !env.lookup_touched(id2, id1, None)
}

pub fn retired_active_provider_is_not_published_test() -> Result(
  DependencyProviders(ComponentId),
  Nil,
) {
  let env0 = env.new()
  let provider_handle = process.new_ref()
  let #(env1, provider) =
    add_provider(env0, "provider", "k", "v", provider_handle)
  let #(env2, _) = env.plan(env1)
  let env3 = env.activate(env2, provider, ["k"])
  assert env.is_published_provider_in(env3, default_namespace(), "k", provider)
  let assert Ok(env4) = env.mark_retired(env3, provider)
  assert !env.is_published_provider_in(env4, default_namespace(), "k", provider)

  let dependent_handle = process.new_ref()
  let #(env5, dependent) =
    support.add_component(
      env4,
      None,
      support.schema_done("dependent", ["k"], []),
      dependent_handle,
    )
  let assert Error(Nil) = env.current_dependency_providers(env5, dependent)
}

pub fn instantiate_parent_requires_serving_state_test() -> Nil {
  let handle = process.new_ref()
  let #(env0, missing_parent) = env.allocate_id(env.new())
  let assert Error(protocol.InstantiateFailed(rejected, None, _)) =
    env.validate_instantiate_parent(env0, missing_parent)
  assert rejected == missing_parent
  let #(env1, id) =
    support.add_component(
      env0,
      None,
      support.schema_done("parent", [], []),
      handle,
    )
  let assert Error(protocol.InstantiateFailed(rejected_parent, None, _)) =
    env.validate_instantiate_parent(env1, id)
  assert rejected_parent == id
  let #(env2, _) = env.plan(env1)
  let assert Ok(Nil) = env.validate_instantiate_parent(env2, id)
  let env3 = env.loading_ack(env2, id)
  let assert Ok(Nil) = env.validate_instantiate_parent(env3, id)
  let env4 = env.activate(env3, id, [])
  let assert Ok(Nil) = env.validate_instantiate_parent(env4, id)
  let env5 = env.enter_unloading(env4, id, False)
  let assert Error(protocol.InstantiateFailed(rejected_parent, None, _)) =
    env.validate_instantiate_parent(env5, id)
  assert rejected_parent == id
  let assert Ok(env6) = env.mark_retired(env4, id)
  let assert Error(protocol.InstantiateFailed(rejected_parent, None, _)) =
    env.validate_instantiate_parent(env6, id)
  assert rejected_parent == id
}

pub fn became_inactive_retires_remaining_descendants_test() -> Nil {
  let env0 = env.new()
  let parent_handle = process.new_ref()
  let child_handle = process.new_ref()
  let grand_handle = process.new_ref()
  let unrelated_handle = process.new_ref()
  let #(env1, parent) =
    support.add_component(
      env0,
      None,
      support.schema_done("parent", [], []),
      parent_handle,
    )
  let #(env2, child) =
    support.add_component(
      env1,
      Some(parent),
      support.provides_schema("child", [], [#("c", dynamic.string("c"))]),
      child_handle,
    )
  let #(env3, grand) =
    support.add_component(
      env2,
      Some(child),
      support.provides_schema("grand", [], [#("g", dynamic.string("g"))]),
      grand_handle,
    )
  let #(env4, unrelated) =
    support.add_component(
      env3,
      None,
      support.provides_schema("unrelated", [], [#("u", dynamic.string("u"))]),
      unrelated_handle,
    )
  let #(env5, _) = env.plan(env4)
  let env6 = env.activate(env5, parent, [])
  let env7 = env.activate(env6, child, ["c"])
  let env8 = env.activate(env7, grand, ["g"])
  let env9 = env.activate(env8, unrelated, ["u"])
  let env10 = env.enter_unloading(env9, parent, True)
  let env11 = env.became_inactive(env10, parent)
  let #(_, actions) = env.plan(env11)
  let stops =
    list.filter(actions, fn(action: env.Action) -> Bool {
      case action {
        env.StopComponent(_) -> True
        _ -> False
      }
    })
  assert list.length(stops) == 2
  assert list.any(stops, fn(action: env.Action) -> Bool {
    case action {
      env.StopComponent(handle) -> handle == child_handle
      _ -> False
    }
  })
  assert list.any(stops, fn(action: env.Action) -> Bool {
    case action {
      env.StopComponent(handle) -> handle == grand_handle
      _ -> False
    }
  })
  assert !list.any(actions, fn(action: env.Action) -> Bool {
    case action {
      env.StopComponent(handle) -> handle == unrelated_handle
      _ -> False
    }
  })
  assert !list.any(actions, fn(action: env.Action) -> Bool {
    case action {
      env.StopComponent(handle) -> handle == parent_handle
      _ -> False
    }
  })
}
