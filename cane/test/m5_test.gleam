import cane/core
import cane/effect as eff
import cane/env
import cane/key
import cane/runtime/process
import cane/step_result as sr
import cane/types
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

fn provider_schema(
  contract: key.KeyContract(a),
  value: a,
) -> eff.ComponentSchema {
  key.schema(
    contract,
    "provider-" <> key.namespace_of(contract) <> "-" <> key.key_of(contract),
    [],
    fn() -> eff.Effect {
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(key.provide(contract, value)), support.done())
      })
    },
  )
}

fn dependent_schema(
  namespace: String,
  deps: List(String),
) -> eff.ComponentSchema {
  eff.schema_in(namespace, "dependent", deps, [], support.done)
}

fn lookup_text(
  handle: core.CoreHandle,
  caller: Int,
  key_name: String,
  contract: key.KeyContract(String),
) -> String {
  let assert Ok(outcome) = core.lookup(handle, caller, key_name)
  assert outcome.errors == []
  let assert Some(value) = outcome.value
  let assert Ok(text) = key.decode(contract, value)
  text
}

fn read_handler(
  report: process.ActorRef(String),
  tag: String,
) -> types.OperationHandler {
  fn(_arg: dynamic.Dynamic, current: Option(types.Value)) -> Result(
    #(types.Value, types.Value),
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
  contract: key.KeyContract(String),
  value: String,
  report: process.ActorRef(String),
) -> eff.ComponentSchema {
  key.schema(contract, "service-" <> value, [], fn() -> eff.Effect {
    eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      #(eff.Next(key.provide(contract, value)), support.done())
    })
  })
  |> eff.with_operation(
    key.key_of(contract),
    "get",
    read_handler(report, value),
  )
}

fn observer_schema(
  service: key.KeyContract(String),
  observed: key.KeyContract(String),
) -> eff.ComponentSchema {
  let after =
    eff.Effect(fn(last: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      case key.decode_outcome(service, last) {
        Ok(text) -> #(eff.Next(key.provide(observed, text)), support.done())
        Error(_) -> #(eff.Abort, support.done())
      }
    })
  key.schema(observed, "observer", [key.key_of(service)], fn() -> eff.Effect {
    eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      #(eff.Next(eff.Operate(key.key_of(service), "get", dynamic.nil())), after)
    })
  })
}

pub fn typed_contract_roundtrip_and_outcome_decode_test() -> Nil {
  let limit = key.contract("metrics", "limit", ["read", "write"], int_decoder)
  assert key.key_of(limit) == "limit"
  assert key.namespace_of(limit) == "metrics"
  assert key.schema_of(limit)
    == types.KeySchema(name: "limit", ops: ["read", "write"])
  case key.provide(limit, 42) {
    eff.Provide(provided_key, encoded) -> {
      assert provided_key == "limit"
      assert key.decode(limit, encoded) == Ok(42)
      assert key.decode_outcome(limit, sr.Value(encoded)) == Ok(42)
      assert key.decode_outcome(limit, sr.Custom(encoded))
        == Error("custom result is not a key value")
      assert key.decode_outcome(limit, sr.Component(7))
        == Error("component result is not a key value")
      assert key.decode_outcome(limit, sr.Nothing)
        == Error("missing step result")
    }
    _ -> panic as "expected provide step"
  }
  let fallback = key.default_contract("limit", [], int_decoder)
  assert key.namespace_of(fallback) == types.default_namespace
  assert key.decode(fallback, dynamic.string("not-int"))
    == Error("expected int")
}

pub fn contract_schema_scopes_namespace_and_provides_test() -> Nil {
  let limit = key.contract("metrics", "limit", ["read"], int_decoder)
  let provider =
    key.schema(limit, "limits", [], fn() -> eff.Effect {
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(key.provide(limit, 7)), support.done())
      })
    })
  assert provider.namespace == "metrics"
  assert provider.provides == ["limit"]
  let assert Ok(runtime) = core.start()
  let assert Ok(out) = core.insert(runtime, None, provider)
  assert out.errors == []
  let provider_id = out.value
  let assert Ok(found) = core.lookup(runtime, provider_id, "limit")
  assert found.errors == []
  let assert Some(value) = found.value
  assert key.decode(limit, value) == Ok(7)

  let default_limit = key.default_contract("limit", [], int_decoder)
  let default_provider =
    key.schema(default_limit, "default-limits", [], fn() -> eff.Effect {
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(key.provide(default_limit, 9)), support.done())
      })
    })
  let assert Ok(default_out) = core.insert(runtime, None, default_provider)
  assert default_out.errors == []
  let assert Ok(default_found) =
    core.lookup(runtime, default_out.value, "limit")
  assert default_found.errors == []
  let assert Some(default_value) = default_found.value
  assert key.decode(default_limit, default_value) == Ok(9)
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == types.Stable
  assert settled.errors == []
}

pub fn namespace_env_partition_test() -> Nil {
  let env0 = env.new()
  let handle_a = process.new_ref()
  let handle_b = process.new_ref()
  let schema_a = eff.schema_in("tenant-a", "a", [], ["k"], support.done)
  let schema_b = eff.schema_in("tenant-b", "b", [], ["k"], support.done)
  let #(env1, id_a) = env.add_component(env0, None, schema_a, handle_a)
  let #(env2, id_b) = env.add_component(env1, None, schema_b, handle_b)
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
  assert env.is_published_provider_in(env5, "tenant-a", "k", id_a)
  assert env.is_published_provider_in(env5, "tenant-b", "k", id_b)
  assert !env.is_published_provider_in(env5, "tenant-b", "k", id_a)
  assert !env.is_published_provider_in(env5, "tenant-a", "k", id_b)
  assert !env.is_published_provider_in(env5, types.default_namespace, "k", id_a)
  let dep_handle = process.new_ref()
  let dep_schema = dependent_schema("tenant-b", ["k"])
  let #(env6, dep_id) = env.add_component(env5, None, dep_schema, dep_handle)
  let assert Ok(view) = env.target_view(env6, dep_id)
  assert view == dict.from_list([#("k", id_b)])
}

pub fn namespace_isolation_core_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let contract_a = key.contract("tenant-a", "db", [], string_decoder)
  let contract_b = key.contract("tenant-b", "db", [], string_decoder)
  let assert Ok(out_a) =
    core.insert(runtime, None, provider_schema(contract_a, "A"))
  assert out_a.errors == []
  let id_a = out_a.value
  let assert Ok(out_b) =
    core.insert(runtime, None, provider_schema(contract_b, "B"))
  assert out_b.errors == []
  let id_b = out_b.value
  assert lookup_text(runtime, id_a, "db", contract_a) == "A"
  assert lookup_text(runtime, id_b, "db", contract_b) == "B"

  let assert Ok(dup_out) =
    core.insert(runtime, None, provider_schema(contract_a, "A2"))
  assert dup_out.errors == []
  let dup_id = dup_out.value
  let assert Ok(dup_lookup) = core.lookup(runtime, dup_id, "db")
  assert dup_lookup.value == None
  assert lookup_text(runtime, id_b, "db", contract_b) == "B"

  let assert Ok(dep_a_out) =
    core.insert(runtime, None, dependent_schema("tenant-a", ["db"]))
  assert dep_a_out.errors == []
  let dep_a_id = dep_a_out.value
  let assert Ok(dep_b_out) =
    core.insert(runtime, None, dependent_schema("tenant-b", ["db"]))
  assert dep_b_out.errors == []
  let dep_b_id = dep_b_out.value
  assert lookup_text(runtime, dep_a_id, "db", contract_a) == "A"
  assert lookup_text(runtime, dep_b_id, "db", contract_b) == "B"

  let assert Ok(retired) = core.retire(runtime, id_a)
  assert retired.errors == []
  let assert Error(types.CoreEnvError(types.UnknownComponent(removed_a))) =
    core.lookup(runtime, id_a, "db")
  assert removed_a == id_a
  assert lookup_text(runtime, dep_a_id, "db", contract_a) == "A2"
  assert lookup_text(runtime, dep_b_id, "db", contract_b) == "B"
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == types.Stable
}

pub fn replace_reactivates_dependent_with_new_value_test() -> Nil {
  let assert Ok(runtime) = core.start()
  let reads = process.new_ref()
  let backend = key.default_contract("backend", ["get"], string_decoder)
  let observed = key.default_contract("backend_seen", [], string_decoder)
  let assert Ok(provider_out) =
    core.insert(runtime, None, service_schema(backend, "v1", reads))
  assert provider_out.errors == []
  let old_id = provider_out.value
  let assert Ok(observer_out) =
    core.insert(runtime, None, observer_schema(backend, observed))
  assert observer_out.errors == []
  let observer_id = observer_out.value
  assert process.receive(reads, 1000) == Ok("v1")
  assert lookup_text(runtime, observer_id, "backend_seen", observed) == "v1"

  let assert Ok(replaced) =
    core.replace(runtime, old_id, service_schema(backend, "v2", reads))
  assert replaced.errors == []
  let new_id = replaced.value
  assert new_id != old_id
  assert process.receive(reads, 1000) == Ok("v2")
  assert lookup_text(runtime, observer_id, "backend_seen", observed) == "v2"
  let assert Error(types.CoreEnvError(types.UnknownComponent(removed))) =
    core.lookup(runtime, old_id, "backend")
  assert removed == old_id
  assert lookup_text(runtime, new_id, "backend", backend) == "v2"
  let assert Ok(settled) = core.settle(runtime)
  assert settled.value == types.Stable
  assert settled.errors == []
}
