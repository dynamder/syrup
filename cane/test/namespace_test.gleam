import cane/component/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import cane/core
import cane/effect as eff
import cane/env
import cane/key.{
  type Key, type KeySchema, type Namespace, default_namespace, key_schema,
  named_namespace, namespace_label,
}
import cane/runtime/process
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn provider_schema(schema: KeySchema, value: a) -> eff.ComponentSchema {
  eff.schema(
    "provider-" <> namespace_label(schema.namespace) <> "-" <> schema.name,
    fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.provide(schema, value), support.done())
      })
    },
  )
  |> eff.in_namespace(schema.namespace)
  |> eff.provides([schema.name])
  |> eff.build()
}

fn dependent_schema(
  namespace: Namespace,
  deps: List(Key),
) -> eff.ComponentSchema {
  eff.schema("dependent", support.done)
  |> eff.in_namespace(namespace)
  |> eff.required(deps)
  |> eff.build()
}

fn read_handler(
  report: process.ActorRef(String),
  tag: String,
) -> OperationHandler {
  fn(_arg: OperationArg, current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    process.send(report, tag)
    case current {
      Some(value) -> Ok(#(value, value))
      None -> Error("binding missing")
    }
  }
}

fn service_schema(
  schema: KeySchema,
  value: String,
  report: process.ActorRef(String),
) -> eff.ComponentSchema {
  eff.schema("service-" <> value, fn() -> eff.Effect {
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.provide(schema, value), support.done())
    })
  })
  |> eff.in_namespace(schema.namespace)
  |> eff.provides([schema.name])
  |> eff.operation(schema.name, "get", read_handler(report, value))
  |> eff.build()
}

fn observer_schema(
  service: KeySchema,
  observed: KeySchema,
) -> eff.ComponentSchema {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case eff.decode_outcome(support.decode_string, last) {
        Ok(text) -> #(eff.provide(observed, text), support.done())
        Error(_) -> #(eff.Abort, support.done())
      }
    })
  eff.schema("observer", fn() -> eff.Effect {
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Call(service.name, "get", dynamic.nil()), after)
    })
  })
  |> eff.in_namespace(observed.namespace)
  |> eff.required([service.name])
  |> eff.provides([observed.name])
  |> eff.build()
}

pub fn typed_contract_roundtrip_and_outcome_decode_test() -> Nil {
  let assert Ok(metrics) = named_namespace("metrics")
  let assert Ok(limit) = key_schema(metrics, "limit", ["read", "write"])
  assert namespace_label(limit.namespace) == "metrics"
  assert limit.name == "limit"
  assert limit.ops == ["read", "write"]
  case eff.provide(limit, 42) {
    eff.Provide(provided_key, encoded) -> {
      assert provided_key == "limit"
      assert support.decode_int(encoded) == Ok(42)
      assert eff.decode_outcome(support.decode_int, eff.Value(encoded))
        == Ok(42)
      assert eff.decode_outcome(support.decode_int, eff.Custom(encoded))
        == Error("custom feedback is not a key value")
      let assert [seven] = support.allocate_ids(1)
      assert eff.decode_outcome(support.decode_int, eff.Component(seven))
        == Error("component feedback is not a key value")
      assert eff.decode_outcome(support.decode_int, eff.Nothing)
        == Error("missing effect feedback")
    }
    _ -> panic as "expected provide action"
  }
  let assert Ok(fallback) = key_schema(default_namespace(), "limit", [])
  assert fallback.namespace == default_namespace()
  assert support.decode_int(dynamic.string("not-int")) == Error("expected int")
  Nil
}

pub fn contract_schema_scopes_namespace_and_provides_test() -> Nil {
  let assert Ok(metrics) = named_namespace("metrics")
  let assert Ok(limit) = key_schema(metrics, "limit", ["read"])
  let provider =
    eff.schema("limits", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.provide(limit, 7), support.done())
      })
    })
    |> eff.in_namespace(limit.namespace)
    |> eff.provides([limit.name])
    |> eff.build()
  assert namespace_label(provider.namespace) == "metrics"
  assert provider.provides == ["limit"]
  let assert Ok(runtime) = core.start()
  let provider_id = support.insert_ok(runtime, None, provider)
  support.assert_lookup_int(runtime, provider_id, "limit", 7)

  let assert Ok(default_limit) = key_schema(default_namespace(), "limit", [])
  let default_provider =
    eff.schema("default-limits", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.provide(default_limit, 9), support.done())
      })
    })
    |> eff.provides([default_limit.name])
    |> eff.build()
  let default_id = support.insert_ok(runtime, None, default_provider)
  support.assert_lookup_int(runtime, default_id, "limit", 9)
  support.settle_stable(runtime)
}

pub fn namespace_env_partition_test() -> Nil {
  let env0 = env.new()
  let handle_a = process.new_ref()
  let handle_b = process.new_ref()
  let assert Ok(tenant_a) = named_namespace("tenant-a")
  let assert Ok(tenant_b) = named_namespace("tenant-b")
  let schema_a =
    eff.schema("a", support.done)
    |> eff.in_namespace(tenant_a)
    |> eff.provides(["k"])
    |> eff.build()
  let schema_b =
    eff.schema("b", support.done)
    |> eff.in_namespace(tenant_b)
    |> eff.provides(["k"])
    |> eff.build()
  let #(env1, id_a) = support.add_component(env0, None, schema_a, handle_a)
  let #(env2, id_b) = support.add_component(env1, None, schema_b, handle_b)
  let #(env3, actions) = env.plan(env2)
  let starts =
    list.filter(actions, fn(action: env.Action) -> Bool {
      case action {
        env.StartComponent(_, _, _) -> True
        _ -> False
      }
    })
  assert list.length(starts) == 2
  let env4 = env.activate(env3, id_a, ["k"])
  let env5 = env.activate(env4, id_b, ["k"])
  assert env.is_published_provider_in(env5, tenant_a, "k", id_a)
  assert env.is_published_provider_in(env5, tenant_b, "k", id_b)
  assert !env.is_published_provider_in(env5, tenant_b, "k", id_a)
  assert !env.is_published_provider_in(env5, tenant_a, "k", id_b)
  assert !env.is_published_provider_in(env5, default_namespace(), "k", id_a)
  let dep_handle = process.new_ref()
  let dep_schema = dependent_schema(tenant_b, ["k"])
  let #(env6, dep_id) =
    support.add_component(env5, None, dep_schema, dep_handle)
  let assert Ok(dependency_providers) =
    env.current_dependency_providers(env6, dep_id)
  assert dependency_providers == dict.from_list([#("k", id_b)])
}

pub fn namespace_isolation_core_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let assert Ok(tenant_a) = named_namespace("tenant-a")
  let assert Ok(tenant_b) = named_namespace("tenant-b")
  let assert Ok(contract_a) = key_schema(tenant_a, "db", [])
  let assert Ok(contract_b) = key_schema(tenant_b, "db", [])
  let id_a = support.insert_ok(runtime, None, provider_schema(contract_a, "A"))
  let id_b = support.insert_ok(runtime, None, provider_schema(contract_b, "B"))
  support.assert_lookup_string(runtime, id_a, "db", "A")
  support.assert_lookup_string(runtime, id_b, "db", "B")

  let dup_id =
    support.insert_ok(runtime, None, provider_schema(contract_a, "A2"))
  support.assert_lookup_none(runtime, dup_id, "db")
  support.assert_lookup_string(runtime, id_b, "db", "B")

  let dep_a_id =
    support.insert_ok(runtime, None, dependent_schema(tenant_a, ["db"]))
  let dep_b_id =
    support.insert_ok(runtime, None, dependent_schema(tenant_b, ["db"]))
  support.assert_lookup_string(runtime, dep_a_id, "db", "A")
  support.assert_lookup_string(runtime, dep_b_id, "db", "B")

  support.retire_ok(runtime, id_a)
  support.assert_unknown(runtime, id_a, "db")
  support.assert_lookup_string(runtime, dep_a_id, "db", "A2")
  support.assert_lookup_string(runtime, dep_b_id, "db", "B")
  support.settle_stable(runtime)
}

pub fn replace_reactivates_dependent_with_new_value_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let reads = process.new_ref()
  let assert Ok(backend) = key_schema(default_namespace(), "backend", ["get"])
  let assert Ok(observed) = key_schema(default_namespace(), "backend_seen", [])
  let old_id =
    support.insert_ok(runtime, None, service_schema(backend, "v1", reads))
  let observer_id =
    support.insert_ok(runtime, None, observer_schema(backend, observed))
  assert process.receive(reads, 1000) == Ok("v1")
  support.assert_lookup_string(runtime, observer_id, "backend_seen", "v1")

  let assert Ok(replaced) =
    core.replace(runtime, old_id, service_schema(backend, "v2", reads))
  assert replaced.errors == []
  let new_id = replaced.value
  assert new_id != old_id
  assert process.receive(reads, 1000) == Ok("v2")
  support.assert_lookup_string(runtime, observer_id, "backend_seen", "v2")
  support.assert_unknown(runtime, old_id, "backend")
  support.assert_lookup_string(runtime, new_id, "backend", "v2")
  support.settle_stable(runtime)
}
