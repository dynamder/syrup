import cane/component_id.{type ComponentId}
import cane/core
import cane/effect as eff
import cane/env
import cane/key.{
  type Key, type KeySchema, type Namespace, default_namespace, key_schema,
  named_namespace, namespace_label,
}
import cane/protocol
import cane/runtime/process
import cane/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn string_decoder(data: dynamic.Dynamic) -> Result(String, String) {
  case decode.run(data, decode.string) {
    Ok(text) -> Ok(text)
    Error(_) -> Error("expected string")
  }
}

fn int_decoder(data: dynamic.Dynamic) -> Result(Int, String) {
  case decode.run(data, decode.int) {
    Ok(number) -> Ok(number)
    Error(_) -> Error("expected int")
  }
}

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
  |> eff.requires(deps)
  |> eff.build()
}

fn lookup_text(
  handle: core.CoreHandle,
  caller: ComponentId,
  key_name: String,
  decoder: fn(Value) -> Result(String, String),
) -> String {
  let assert Ok(outcome) = core.lookup(handle, caller, key_name)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  let assert Ok(text) = decoder(value)
  text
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
      case eff.decode_outcome(string_decoder, last) {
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
  |> eff.requires([service.name])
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
      assert int_decoder(encoded) == Ok(42)
      assert eff.decode_outcome(int_decoder, eff.Value(encoded)) == Ok(42)
      assert eff.decode_outcome(int_decoder, eff.Custom(encoded))
        == Error("custom feedback is not a key value")
      let assert [seven] = support.allocate_ids(1)
      assert eff.decode_outcome(int_decoder, eff.Component(seven))
        == Error("component feedback is not a key value")
      assert eff.decode_outcome(int_decoder, eff.Nothing)
        == Error("missing effect feedback")
    }
    _ -> panic as "expected provide action"
  }
  let assert Ok(fallback) = key_schema(default_namespace(), "limit", [])
  assert fallback.namespace == default_namespace()
  assert int_decoder(dynamic.string("not-int")) == Error("expected int")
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
  let assert Ok(out) = core.insert(runtime, None, provider)
  assert out.errors == []
  let provider_id = out.value
  let assert Ok(found) = core.lookup(runtime, provider_id, "limit")
  assert found.errors == []
  let assert Some(value) = found.value
  assert int_decoder(value) == Ok(7)

  let assert Ok(default_limit) = key_schema(default_namespace(), "limit", [])
  let default_provider =
    eff.schema("default-limits", fn() -> eff.Effect {
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.provide(default_limit, 9), support.done())
      })
    })
    |> eff.provides([default_limit.name])
    |> eff.build()
  let assert Ok(default_out) = core.insert(runtime, None, default_provider)
  assert default_out.errors == []
  let assert Ok(default_found) =
    core.lookup(runtime, default_out.value, "limit")
  assert default_found.errors == []
  let assert Some(default_value) = default_found.value
  assert int_decoder(default_value) == Ok(9)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == protocol.Stable
  assert settled.errors == []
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
        env.StartComponent(_, _) -> True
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
  let assert Ok(out_a) =
    core.insert(runtime, None, provider_schema(contract_a, "A"))
  assert out_a.errors == []
  let id_a = out_a.value
  let assert Ok(out_b) =
    core.insert(runtime, None, provider_schema(contract_b, "B"))
  assert out_b.errors == []
  let id_b = out_b.value
  assert lookup_text(runtime, id_a, "db", string_decoder) == "A"
  assert lookup_text(runtime, id_b, "db", string_decoder) == "B"

  let assert Ok(dup_out) =
    core.insert(runtime, None, provider_schema(contract_a, "A2"))
  assert dup_out.errors == []
  let dup_id = dup_out.value
  let assert Ok(dup_lookup) = core.lookup(runtime, dup_id, "db")
  assert dup_lookup.value == None
  assert lookup_text(runtime, id_b, "db", string_decoder) == "B"

  let assert Ok(dep_a_out) =
    core.insert(runtime, None, dependent_schema(tenant_a, ["db"]))
  assert dep_a_out.errors == []
  let dep_a_id = dep_a_out.value
  let assert Ok(dep_b_out) =
    core.insert(runtime, None, dependent_schema(tenant_b, ["db"]))
  assert dep_b_out.errors == []
  let dep_b_id = dep_b_out.value
  assert lookup_text(runtime, dep_a_id, "db", string_decoder) == "A"
  assert lookup_text(runtime, dep_b_id, "db", string_decoder) == "B"

  let assert Ok(retired) = core.retire(runtime, id_a)
  assert retired.errors == []
  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(removed_a))) =
    core.lookup(runtime, id_a, "db")
  assert removed_a == id_a
  assert lookup_text(runtime, dep_a_id, "db", string_decoder) == "A2"
  assert lookup_text(runtime, dep_b_id, "db", string_decoder) == "B"
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == protocol.Stable
}

pub fn replace_reactivates_dependent_with_new_value_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let reads = process.new_ref()
  let assert Ok(backend) = key_schema(default_namespace(), "backend", ["get"])
  let assert Ok(observed) = key_schema(default_namespace(), "backend_seen", [])
  let assert Ok(provider_out) =
    core.insert(runtime, None, service_schema(backend, "v1", reads))
  assert provider_out.errors == []
  let old_id = provider_out.value
  let assert Ok(observer_out) =
    core.insert(runtime, None, observer_schema(backend, observed))
  assert observer_out.errors == []
  let observer_id = observer_out.value
  assert process.receive(reads, 1000) == Ok("v1")
  assert lookup_text(runtime, observer_id, "backend_seen", string_decoder)
    == "v1"

  let assert Ok(replaced) =
    core.replace(runtime, old_id, service_schema(backend, "v2", reads))
  assert replaced.errors == []
  let new_id = replaced.value
  assert new_id != old_id
  assert process.receive(reads, 1000) == Ok("v2")
  assert lookup_text(runtime, observer_id, "backend_seen", string_decoder)
    == "v2"
  let assert Error(protocol.CoreEnvError(protocol.UnknownComponent(removed))) =
    core.lookup(runtime, old_id, "backend")
  assert removed == old_id
  assert lookup_text(runtime, new_id, "backend", string_decoder) == "v2"
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == protocol.Stable
  assert settled.errors == []
}
