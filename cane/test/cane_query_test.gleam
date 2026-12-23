import cane/bindings
import cane/context
import cane/env
import cane/error.{UnknownInstance}
import cane/event.{Insert}
import cane/providers
import cane/query
import cane/step
import gleam/dict
import gleam/option.{None, Some}
import support/fixtures

fn active_pair() -> env.Env {
  let #(env_state, _) =
    step.step(
      env.empty(),
      Insert(
        fixtures.name("provider"),
        fixtures.simple_component([], fixtures.key("ns/d"), "d-value"),
      ),
      30,
    )
  let #(env_state, _) =
    step.step(
      env_state,
      Insert(
        fixtures.name("consumer"),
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

fn required_for(env_state: env.Env, name: String) -> providers.Providers {
  let assert Ok(Some(required)) =
    query.required_providers(env_state, fixtures.name(name))
  required
}

pub fn visible_services_and_providers_test() {
  let env_state = active_pair()
  assert query.visible_services(env_state)
    == fixtures.table([
      #("ns/d", "d-value"),
      #("ns/c", "c-value"),
    ])
  assert query.provider_of(env_state, fixtures.key("ns/d"))
    == Some(fixtures.name("provider"))
  assert query.deps_satisfied(env_state, fixtures.keys(["ns/d"]))
  assert query.provider_of(env_state, fixtures.key("ns/missing")) == None
  assert query.required_providers(env_state, fixtures.name("provider"))
    == Ok(Some(providers.empty()))
  assert providers.get(
      required_for(env_state, "consumer"),
      fixtures.key("ns/d"),
    )
    == Ok(fixtures.name("provider"))
  assert query.required_providers(env_state, fixtures.name("missing"))
    == Error(UnknownInstance(fixtures.name("missing")))
}

pub fn dependents_and_settled_test() {
  let env_state = active_pair()
  assert query.has_dependents(env_state, fixtures.name("provider"))
  assert !query.has_dependents(env_state, fixtures.name("consumer"))
  assert query.is_settled(env_state)
  let #(pending, _) =
    step.step(
      env_state,
      Insert(
        fixtures.name("pending"),
        fixtures.simple_component(
          [fixtures.key("ns/missing")],
          fixtures.key("ns/p"),
          "p-value",
        ),
      ),
      30,
    )
  assert query.is_settled(pending)
  assert query.required_providers(pending, fixtures.name("pending")) == Ok(None)
  assert query.visible_services(pending) == query.visible_services(env_state)
}

pub fn context_reads_dependency_values_test() {
  let env_state = active_pair()
  let required = required_for(env_state, "consumer")
  let assert Ok(ctx) =
    query.context_for(env_state, fixtures.name("consumer"), required)
  assert context.name(ctx) == fixtures.name("consumer")
  assert bindings.table(context.bindings(ctx))
    == fixtures.table([#("ns/c", "c-value")])
  assert context.dep_value(ctx, fixtures.key("ns/d"))
    == Some(fixtures.value("d-value"))
  assert context.dep_value(ctx, fixtures.key("ns/c")) == None
  assert dict.size(context.dep_values(ctx)) == 1
}
