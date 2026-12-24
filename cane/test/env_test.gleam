import cane/core
import cane/env
import cane/runtime/ffi
import cane/types
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import support

pub fn conflicting_provider_waits_then_activates_test() {
  let assert Ok(handle) = core.start()
  let first =
    support.provides_schema("first", [], [#("k", dynamic.string("one"))])
  let assert Ok(outcome1) = core.insert(handle, None, first)
  assert outcome1.errors == []
  let first_id = outcome1.value
  let second =
    support.provides_schema("second", [], [#("k", dynamic.string("two"))])
  let assert Ok(outcome2) = core.insert(handle, None, second)
  assert outcome2.errors == []
  let second_id = outcome2.value

  let assert Ok(found1) = core.lookup(handle, first_id, "k")
  let assert Some(value1) = found1.value
  assert support.decode_string(value1) == Ok("one")
  let assert Ok(waiting) = core.lookup(handle, second_id, "k")
  assert waiting.value == None

  let assert Ok(retired) = core.retire(handle, first_id)
  assert retired.errors == []
  let assert Error(error1) = core.lookup(handle, first_id, "k")
  assert error1 == types.CoreEnvError(types.UnknownComponent(first_id))
  let assert Ok(found2) = core.lookup(handle, second_id, "k")
  let assert Some(value2) = found2.value
  assert support.decode_string(value2) == Ok("two")
  let assert Ok(settled) = core.settle(handle)
  assert settled.errors == []
  assert settled.value == types.Stable
}

pub fn retired_inactive_is_removed_test() {
  let assert Ok(handle) = core.start()
  let schema = support.schema_done("waiting", ["missing"], [])
  let assert Ok(outcome) = core.insert(handle, None, schema)
  assert outcome.errors == []
  let id = outcome.value
  let assert Ok(first) = core.settle(handle)
  assert first.value == types.Stable
  let assert Ok(waiting) = core.lookup(handle, id, "missing")
  assert waiting.value == None

  let assert Ok(retired) = core.retire(handle, id)
  assert retired.errors == []
  let assert Ok(settled) = core.settle(handle)
  assert settled.value == types.Stable
  let assert Error(error) = core.lookup(handle, id, "missing")
  assert error == types.CoreEnvError(types.UnknownComponent(id))
}

pub fn provider_view_change_stops_loading_and_active_test() {
  let env0 = env.new()
  let provider_handle = ffi.new_subject()
  let loading_handle = ffi.new_subject()
  let active_handle = ffi.new_subject()
  let replacement_handle = ffi.new_subject()
  let #(env1, provider) =
    env.add_component(
      env0,
      support.provides_schema("provider", [], [#("k", dynamic.string("v"))]),
      provider_handle,
    )
  let #(env2, _) = env.plan(env1)
  let env3 = env.activate(env2, provider, ["k"])

  let #(env4, loading_dep) =
    env.add_component(
      env3,
      support.schema_done("loading", ["k"], []),
      loading_handle,
    )
  let #(env5, _) = env.plan(env4)
  let env6 = env.loading_ack(env5, loading_dep)

  let #(env7, active_dep) =
    env.add_component(
      env6,
      support.schema_done("active", ["k"], []),
      active_handle,
    )
  let #(env8, _) = env.plan(env7)
  let env9 = env.activate(env8, active_dep, [])

  let env10 = env.enter_unloading(env9, provider, False)
  let #(env11, replacement) =
    env.add_component(
      env10,
      support.provides_schema("replacement", [], [#("k", dynamic.string("v2"))]),
      replacement_handle,
    )
  let env12 = env.activate(env11, replacement, ["k"])

  let assert Ok(replacement_view) = env.target_view(env12, loading_dep)
  assert replacement_view == dict.from_list([#("k", replacement)])
  let #(_, actions) = env.plan(env12)
  let stops =
    list.filter(actions, fn(action) {
      case action {
        env.StopComponent(_) -> True
        _ -> False
      }
    })
  assert list.length(stops) == 2
}

pub fn published_provider_tracks_active_provider_test() {
  let env0 = env.new()
  let provider_handle = ffi.new_subject()
  let replacement_handle = ffi.new_subject()
  let #(env1, provider) =
    env.add_component(
      env0,
      support.provides_schema("provider", [], [#("k", dynamic.string("v"))]),
      provider_handle,
    )
  let #(env2, _) = env.plan(env1)
  assert !env.is_published_provider(env2, "k", provider)
  let env3 = env.activate(env2, provider, ["k"])
  assert env.is_published_provider(env3, "k", provider)
  let env4 = env.enter_unloading(env3, provider, False)
  assert !env.is_published_provider(env4, "k", provider)

  let #(env5, replacement) =
    env.add_component(
      env4,
      support.provides_schema("replacement", [], [#("k", dynamic.string("v2"))]),
      replacement_handle,
    )
  assert !env.is_published_provider(env5, "k", replacement)
  let env6 = env.activate(env5, replacement, ["k"])
  assert env.is_published_provider(env6, "k", replacement)
  assert !env.is_published_provider(env6, "k", provider)
}

pub fn lookup_invalidation_only_touches_involved_components_test() {
  assert !env.lookup_touched(3, 1, Some(2))
  assert env.lookup_touched(2, 1, Some(2))
  assert env.lookup_touched(1, 1, Some(2))
  assert env.lookup_touched(1, 1, None)
  assert !env.lookup_touched(2, 1, None)
}
