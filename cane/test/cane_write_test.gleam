import cane/kernel/env
import cane/kernel/operations
import cane/kernel/query
import cane/model/changes
import cane/model/effect.{type Component}
import cane/model/protocol
import cane/model/values
import gleam/dict
import support/driver
import support/fixtures

fn insert(
  env_state: env.Env,
  raw_name: String,
  component: Component,
) -> #(env.Env, List(protocol.Action)) {
  driver.step(env_state, protocol.Insert(fixtures.id(raw_name), component), 80)
}

pub fn write_outside_own_provides_is_rejected_test() {
  let narrow = fixtures.keys(["ns/c"])
  let wide = fixtures.keys(["ns/c", "ns/x"])
  let iter =
    fixtures.make_effect(wide, [
      fixtures.table([#("ns/c", "c1"), #("ns/x", "x")]),
    ])
  let component = fixtures.component_with_effect([], narrow, iter)
  let #(env_state, actions) =
    driver.step(env.empty(), protocol.Insert(fixtures.id("C"), component), 20)
  assert actions
    == [
      protocol.Reject(protocol.UndeclaredKey(
        fixtures.id("C"),
        values.UndeclaredKey(fixtures.key("ns/x")),
      )),
    ]
  assert !env.has_instance(env_state, fixtures.id("C"))
}

pub fn dependency_add_without_bound_view_is_rejected_test() {
  let d = fixtures.key("ns/d")
  let e = fixtures.key("ns/e")
  let provider =
    fixtures.component([], [d, e], [
      fixtures.table([#("ns/d", "d-value")]),
    ])
  let consumer = fixtures.simple_component([e], fixtures.key("ns/c"), "c-value")
  let #(env_state, _) = insert(env.empty(), "D", provider)
  let #(env_state, _) = insert(env_state, "C", consumer)
  let providers = dict.from_list([#(e, fixtures.id("D"))])
  assert operations.write_dependencies(env_state, fixtures.id("C"), providers, [
      values.SetEntry(e, fixtures.entry("e-value")),
    ])
    == Error(protocol.ProviderViewNotBound(fixtures.id("C")))
}

pub fn dependency_delete_is_rejected_test() {
  let d = fixtures.key("ns/d")
  let #(env_state, _) =
    insert(env.empty(), "D", fixtures.simple_component([], d, "d-value"))
  let #(env_state, _) =
    insert(
      env_state,
      "C",
      fixtures.simple_component([d], fixtures.key("ns/c"), "c-value"),
    )
  let providers = dict.from_list([#(d, fixtures.id("D"))])
  assert operations.write_dependencies(env_state, fixtures.id("C"), providers, [
      values.DeleteEntry(d),
    ])
    == Error(protocol.DependencyKeyRemoval(fixtures.id("C"), d))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d", "d-value"),
        #("ns/c", "c-value"),
      ]),
    )
}

pub fn dependency_value_change_merges_into_existing_table_test() {
  let d1 = fixtures.key("ns/d1")
  let d2 = fixtures.key("ns/d2")
  let provider =
    fixtures.component([], [d1, d2], [
      fixtures.table([#("ns/d1", "d1-old"), #("ns/d2", "d2-keep")]),
    ])
  let #(env_state, _) = insert(env.empty(), "D", provider)
  let #(env_state, _) =
    insert(
      env_state,
      "C",
      fixtures.simple_component([d1], fixtures.key("ns/c"), "c-value"),
    )
  let providers = dict.from_list([#(d1, fixtures.id("D"))])
  let assert Ok(#(after, undo_list)) =
    operations.write_dependencies(env_state, fixtures.id("C"), providers, [
      values.SetEntry(d1, fixtures.entry("d1-new")),
    ])
  let assert [changes.RestoreDependency(key, old)] = undo_list
  assert key == d1
  assert fixtures.read(old) == fixtures.value("d1-old")
  assert fixtures.read_table(query.visible_services(after, fixtures.global()))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d1", "d1-new"),
        #("ns/d2", "d2-keep"),
        #("ns/c", "c-value"),
      ]),
    )
  assert query.read(after, fixtures.id("C"), d1, [])
    == Ok(fixtures.value("d1-new"))
}

pub fn keyed_changes_merge_into_existing_tables_test() {
  let d1 = fixtures.key("ns/d1")
  let d2 = fixtures.key("ns/d2")
  let c1 = fixtures.key("ns/c1")
  let c2 = fixtures.key("ns/c2")
  let c3 = fixtures.key("ns/c3")
  let provider =
    fixtures.component([], [d1, d2], [
      fixtures.table([#("ns/d1", "d1-old"), #("ns/d2", "d2-keep")]),
    ])
  let consumer =
    fixtures.component_with_deltas([d1], [c1, c2, c3], [
      #(fixtures.table([#("ns/c1", "c1-old"), #("ns/c2", "c2-keep")]), []),
      #(fixtures.table([#("ns/c1", "c1-new"), #("ns/c3", "c3-added")]), [
        #(d1, fixtures.entry("d1-new")),
      ]),
    ])
  let #(env_state, _) = insert(env.empty(), "D", provider)
  let #(env_state, actions) = insert(env_state, "C", consumer)
  assert actions
    == [
      protocol.ExposeService(c1, fixtures.id("C")),
      protocol.ExposeService(c3, fixtures.id("C")),
    ]
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("ns/d1", "d1-new"),
        #("ns/d2", "d2-keep"),
        #("ns/c1", "c1-new"),
        #("ns/c3", "c3-added"),
      ]),
    )
  assert query.read(env_state, fixtures.id("C"), d1, [])
    == Ok(fixtures.value("d1-new"))
}

pub fn forged_provider_view_is_rejected_test() {
  let shared = fixtures.key("shared/svc")
  let c_key = fixtures.key("ns/c")
  let provider_a_id = fixtures.id_in("a", "P")
  let provider_b_id = fixtures.id_in("b", "P")
  let provider_a =
    fixtures.component([], [shared], [
      fixtures.table([#("shared/svc", "a-old")]),
    ])
  let provider_b =
    fixtures.component([], [shared], [
      fixtures.table([#("shared/svc", "b-old")]),
    ])
  let consumer = fixtures.simple_component([shared], c_key, "c-value")
  let consumer_id = fixtures.id_in("a", "C")
  let #(env_state, _) =
    driver.step(env.empty(), protocol.Insert(provider_a_id, provider_a), 80)
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(provider_b_id, provider_b), 80)
  let #(env_state, _) =
    driver.step(env_state, protocol.Insert(consumer_id, consumer), 80)
  let forged = dict.from_list([#(shared, provider_b_id)])
  assert operations.write_dependencies(env_state, consumer_id, forged, [
      values.SetEntry(shared, fixtures.entry("a-new")),
    ])
    == Error(protocol.ProviderViewNotBound(consumer_id))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("a"),
    ))
    == fixtures.read_table(
      fixtures.table([
        #("shared/svc", "a-old"),
        #("ns/c", "c-value"),
      ]),
    )
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.namespace("b"),
    ))
    == fixtures.read_table(fixtures.table([#("shared/svc", "b-old")]))
}

pub fn unbound_instance_write_is_rejected_test() {
  let d = fixtures.key("ns/d")
  let missing = fixtures.key("ns/missing")
  let c_key = fixtures.key("ns/c")
  let provider_id = fixtures.id("D")
  let consumer_id = fixtures.id("C")
  let provider = fixtures.simple_component([], d, "d-value")
  let consumer = fixtures.simple_component([d, missing], c_key, "c-value")
  let #(env_state, _) = insert(env.empty(), "D", provider)
  let #(env_state, actions) =
    driver.step(env_state, protocol.Insert(consumer_id, consumer), 80)
  assert actions == []
  let providers = dict.from_list([#(d, provider_id)])
  assert operations.write_dependencies(env_state, consumer_id, providers, [
      values.SetEntry(d, fixtures.entry("d-new")),
    ])
    == Error(protocol.ProviderViewNotBound(consumer_id))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/d", "d-value")]))
}

pub fn dependency_add_missing_provider_key_is_rejected_test() {
  let d = fixtures.key("ns/d")
  let provider_id = fixtures.id("D")
  let consumer_id = fixtures.id("C")
  let provider = fixtures.simple_component([], d, "d-value")
  let consumer = fixtures.simple_component([d], fixtures.key("ns/c"), "c-value")
  let #(env_state, _) = insert(env.empty(), "D", provider)
  let #(env_state, _) = insert(env_state, "C", consumer)
  let assert Ok(empty_table) = values.verify([d], fixtures.empty_table())
  let assert Ok(env_state) =
    env.set_service_table(env_state, provider_id, empty_table)
  let providers = dict.from_list([#(d, provider_id)])
  assert operations.write_dependencies(env_state, consumer_id, providers, [
      values.SetEntry(d, fixtures.entry("d-new")),
    ])
    == Error(protocol.UnboundDependency(consumer_id, d))
  assert fixtures.read_table(query.visible_services(
      env_state,
      fixtures.global(),
    ))
    == fixtures.read_table(fixtures.table([#("ns/c", "c-value")]))
}
