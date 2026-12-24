import cane/kernel/env.{LoadingEntry}
import cane/kernel/query
import cane/kernel/step as kernel_step
import cane/model/changes
import cane/model/effect
import cane/model/identity
import cane/model/protocol
import cane/model/values
import gleam/dynamic
import gleam/option.{None, Some}
import support/driver
import support/fixtures

fn active_pair() -> env.Env {
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("provider"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      30,
    )
  let #(env_state, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("consumer"),
        fixtures.simple_component(
          [fixtures.key("ns/d")],
          fixtures.key("ns/c"),
          "c-value",
        ),
      ),
      30,
    )
  env_state
}

fn insert_with_id(
  env_state: env.Env,
  id: identity.InstanceId,
  component: effect.Component,
) -> env.Env {
  let #(next, _) = driver.step(env_state, protocol.Insert(id, component), 80)
  next
}

fn required_for(env_state: env.Env, name: String) -> values.Providers {
  let assert Ok(Some(required)) =
    query.required_providers(env_state, fixtures.id(name))
  required
}

pub fn visible_services_and_providers_test() {
  let env_state = active_pair()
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
  assert query.provider_of(env_state, fixtures.global(), fixtures.key("ns/d"))
    == Some(fixtures.id("provider"))
  assert query.deps_satisfied(
    env_state,
    fixtures.global(),
    fixtures.keys(["ns/d"]),
  )
  assert query.provider_of(
      env_state,
      fixtures.global(),
      fixtures.key("ns/missing"),
    )
    == None
  assert query.required_providers(env_state, fixtures.id("provider"))
    == Ok(Some(values.empty_providers()))
  assert values.get_provider(
      required_for(env_state, "consumer"),
      fixtures.key("ns/d"),
    )
    == Ok(fixtures.id("provider"))
  assert query.required_providers(env_state, fixtures.id("missing"))
    == Error(protocol.UnknownInstance(fixtures.id("missing")))
}

pub fn dependents_and_settled_test() {
  let env_state = active_pair()
  assert query.has_dependents(env_state, fixtures.id("provider"))
  assert !query.has_dependents(env_state, fixtures.id("consumer"))
  assert query.is_settled(env_state)
  let #(pending, _) =
    driver.step(
      env_state,
      protocol.Insert(
        fixtures.id("pending"),
        fixtures.simple_component(
          [fixtures.key("ns/missing")],
          fixtures.key("ns/p"),
          "p-value",
        ),
      ),
      30,
    )
  assert query.is_settled(pending)
  assert query.required_providers(pending, fixtures.id("pending")) == Ok(None)
  assert fixtures.read_table(query.visible_services(pending, fixtures.global()))
    == fixtures.read_table(query.visible_services(env_state, fixtures.global()))
}

pub fn read_passes_metadata_to_entry_test() {
  let shared = fixtures.key("ns/echo")
  let echo_entry: values.ServiceEntry = fn(metadata) { dynamic.list(metadata) }
  let assert Ok(table) =
    values.verify([shared], fixtures.entry_table([#("ns/echo", echo_entry)]))
  let provider_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(table), effect.no_effect(), fn(_) {
          effect.done()
        }),
      )
    })
  let provider = fixtures.component_with_effect([], [shared], provider_iter)
  let env_state =
    env.empty()
    |> insert_with_id(fixtures.id("provider"), provider)
    |> insert_with_id(
      fixtures.id("consumer"),
      fixtures.simple_component(
        [shared],
        fixtures.key("ns/consumer"),
        "consumer-value",
      ),
    )
  let metadata = [
    dynamic.int(1),
    dynamic.string("tag"),
    dynamic.list([dynamic.bool(True)]),
  ]
  assert query.read(env_state, fixtures.id("consumer"), shared, metadata)
    == Ok(dynamic.list(metadata))
  let other_metadata = [dynamic.string("other")]
  assert query.read(env_state, fixtures.id("consumer"), shared, other_metadata)
    == Ok(dynamic.list(other_metadata))
  assert query.read(env_state, fixtures.id("consumer"), shared, [])
    == Ok(dynamic.list([]))
  assert query.is_settled(env_state)
}

pub fn read_undeclared_dependency_is_rejected_test() {
  let env_state = active_pair()
  let undeclared = fixtures.key("ns/undeclared")
  assert query.read(env_state, fixtures.id("consumer"), undeclared, [])
    == Error(protocol.UndeclaredAccess(fixtures.id("consumer"), undeclared))
  assert query.read(env_state, fixtures.id("missing"), fixtures.key("ns/d"), [])
    == Error(protocol.MissingInstance(fixtures.id("missing")))
}

pub fn read_declared_but_unavailable_dependency_is_rejected_test() {
  let declared = fixtures.key("ns/d")
  let #(env_state, _) =
    driver.step(
      env.empty(),
      protocol.Insert(
        fixtures.id("pending"),
        fixtures.simple_component([declared], fixtures.key("ns/p"), "p-value"),
      ),
      30,
    )
  assert query.read(env_state, fixtures.id("pending"), declared, [])
    == Error(protocol.InactiveAccess(fixtures.id("pending"), declared))
  let provider_absent =
    env.remove_active(active_pair(), fixtures.id("provider"))
  assert query.read(provider_absent, fixtures.id("consumer"), declared, [])
    == Error(protocol.InactiveAccess(fixtures.id("consumer"), declared))
}

pub fn read_routes_to_requesters_realm_test() {
  let shared = fixtures.key("ns/shared")
  let alpha_consumer = fixtures.id_in("alpha", "consumer")
  let beta_consumer = fixtures.id_in("beta", "consumer")
  let env_state =
    env.empty()
    |> insert_with_id(
      fixtures.id("global-provider"),
      fixtures.simple_component([], shared, "global-value"),
    )
    |> insert_with_id(
      fixtures.id_in("alpha", "provider"),
      fixtures.simple_component([], shared, "alpha-value"),
    )
    |> insert_with_id(
      fixtures.id_in("beta", "provider"),
      fixtures.simple_component([], shared, "beta-value"),
    )
    |> insert_with_id(
      fixtures.id("global-consumer"),
      fixtures.simple_component(
        [shared],
        fixtures.key("ns/global-consumer"),
        "global-consumer-value",
      ),
    )
    |> insert_with_id(
      alpha_consumer,
      fixtures.simple_component(
        [shared],
        fixtures.key("ns/alpha-consumer"),
        "alpha-consumer-value",
      ),
    )
    |> insert_with_id(
      beta_consumer,
      fixtures.simple_component(
        [shared],
        fixtures.key("ns/beta-consumer"),
        "beta-consumer-value",
      ),
    )
  assert query.read(env_state, fixtures.id("global-consumer"), shared, [])
    == Ok(fixtures.value("global-value"))
  assert query.read(env_state, alpha_consumer, shared, [])
    == Ok(fixtures.value("alpha-value"))
  assert query.read(env_state, beta_consumer, shared, [])
    == Ok(fixtures.value("beta-value"))
  assert query.is_settled(env_state)
}

pub fn read_during_loading_routes_via_committed_providers_test() {
  let d = fixtures.key("ns/d")
  let consumer_id = fixtures.id("consumer")
  let provider = fixtures.simple_component([], d, "d-value")
  let consumer =
    fixtures.component_with_deltas([d], [fixtures.key("ns/c")], [
      #(fixtures.table([#("ns/c", "c-value")]), [#(d, fixtures.entry("d-new"))]),
    ])
  let env_state =
    env.empty()
    |> insert_with_id(fixtures.id("provider"), provider)
  let #(loading_env, actions) =
    kernel_step.step(env_state, protocol.Insert(consumer_id, consumer), 30)
  let assert [protocol.RunEffect(run_id, token, _)] = actions
  assert run_id == consumer_id
  assert case env.find(loading_env, consumer_id) {
    Some(LoadingEntry(_)) -> True
    _ -> False
  }
  assert !query.is_settled(loading_env)
  assert query.read(loading_env, consumer_id, d, [])
    == Ok(fixtures.value("d-value"))
  let #(resumed, resumed_actions) =
    kernel_step.resume_effect_with(
      loading_env,
      consumer_id,
      token,
      Ok(dynamic.nil()),
      kernel_step.Land,
      30,
    )
  assert resumed_actions
    == [protocol.ExposeService(fixtures.key("ns/c"), consumer_id)]
  assert query.read(resumed, consumer_id, d, []) == Ok(fixtures.value("d-new"))
  assert query.is_settled(resumed)
}
