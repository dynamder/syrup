import cane/effect as eff
import cane/env
import cane/runtime/process
import cane/symbol_table.{
  type SymbolTable, default_namespace, key_schema, named_namespace,
  namespace_label, new_table, scope_key_schema,
}
import gleam/dict
import gleam/list
import gleam/option.{None}
import support

pub fn namespace_validation_and_labels_test() -> Nil {
  assert namespace_label(default_namespace()) == "default"
  assert named_namespace("") == Error("namespace name must not be empty")
  assert named_namespace("   ") == Error("namespace name must not be empty")
  let assert Ok(tenant) = named_namespace("  tenant  ")
  assert namespace_label(tenant) == "tenant"
  let assert Ok(named_default) = named_namespace("default")
  assert namespace_label(named_default) == "default"
  assert named_default != default_namespace()
}

pub fn key_schema_validation_and_scoping_test() -> Nil {
  assert key_schema(default_namespace(), "", [])
    == Error("key name must not be empty")
  assert key_schema(default_namespace(), "   ", [])
    == Error("key name must not be empty")
  let assert Ok(base) = key_schema(default_namespace(), "limit", ["read"])
  let assert Ok(metrics) = named_namespace("metrics")
  let scoped = scope_key_schema(base, metrics)
  assert namespace_label(scoped.namespace) == "metrics"
  assert scoped.name == "limit"
  assert scoped.ops == ["read"]
  assert namespace_label(base.namespace) == "default"
}

pub fn symbol_table_claims_publications_and_withdrawal_test() -> Nil {
  let table: SymbolTable(String) = new_table()
  let ns = default_namespace()
  assert symbol_table.claims_available(table, "p1", ns, ["a", "b"])
  let assert Ok(claimed) = symbol_table.claim(table, "p1", ns, ["a", "b"])
  assert symbol_table.claims_available(claimed, "p1", ns, ["a"])
  assert !symbol_table.claims_available(claimed, "p2", ns, ["b"])
  assert symbol_table.claim(claimed, "p2", ns, ["c", "b"]) == Error("b")
  let assert Ok(reclaimed) = symbol_table.claim(claimed, "p2", ns, ["c"])
  assert symbol_table.claims_available(reclaimed, "p2", ns, ["c"])
  assert !symbol_table.claims_available(reclaimed, "p2", ns, ["a"])

  let published = symbol_table.publish(claimed, "p1", ns, ["a", "b"])
  assert symbol_table.provider_of(published, ns, "a") == Ok("p1")
  assert symbol_table.provider_of(published, ns, "missing") == Error(Nil)
  assert symbol_table.is_published(published, ns, "b", "p1")
  assert !symbol_table.is_published(published, ns, "b", "p2")
  assert symbol_table.resolve(published, ns, ["a", "b"])
    == Ok(dict.from_list([#("a", "p1"), #("b", "p1")]))
  assert symbol_table.resolve(published, ns, ["a", "missing"]) == Error(Nil)

  let withdrawn = symbol_table.withdraw_provider(published, "p1")
  assert symbol_table.provider_of(withdrawn, ns, "a") == Error(Nil)
  assert !symbol_table.is_published(withdrawn, ns, "a", "p1")
  assert symbol_table.resolve(withdrawn, ns, ["a"]) == Error(Nil)
  assert symbol_table.claims_available(withdrawn, "p2", ns, ["a", "b"])
  let assert Ok(last) = symbol_table.claim(withdrawn, "p2", ns, ["a", "b"])
  assert !symbol_table.claims_available(last, "p1", ns, ["a"])
}

pub fn default_and_named_default_namespaces_are_distinct_test() -> Nil {
  let assert Ok(named_default) = named_namespace("default")
  let env0 = env.new()
  let schema_default =
    eff.schema("d", support.done)
    |> eff.provides(["k"])
    |> eff.build()
  let schema_named =
    eff.schema("n", support.done)
    |> eff.in_namespace(named_default)
    |> eff.provides(["k"])
    |> eff.build()
  let #(env1, id_default) =
    env.add_component(env0, None, schema_default, process.new_ref())
  let #(env2, id_named) =
    env.add_component(env1, None, schema_named, process.new_ref())
  let #(env3, actions) = env.plan(env2)
  let starts =
    list.filter(actions, fn(action: env.Action) -> Bool {
      case action {
        env.StartComponent(_, _) -> True
        _ -> False
      }
    })
  assert list.length(starts) == 2
  let env4 = env.activate(env3, id_default, ["k"])
  let env5 = env.activate(env4, id_named, ["k"])
  assert env.is_published_provider_in(
    env5,
    default_namespace(),
    "k",
    id_default,
  )
  assert env.is_published_provider_in(env5, named_default, "k", id_named)
  assert !env.is_published_provider_in(env5, default_namespace(), "k", id_named)
  assert !env.is_published_provider_in(env5, named_default, "k", id_default)

  let dep_default_schema =
    eff.schema("dep-d", support.done)
    |> eff.requires(["k"])
    |> eff.build()
  let dep_named_schema =
    eff.schema("dep-n", support.done)
    |> eff.in_namespace(named_default)
    |> eff.requires(["k"])
    |> eff.build()
  let #(env6, dep_default) =
    env.add_component(env5, None, dep_default_schema, process.new_ref())
  let #(env7, dep_named) =
    env.add_component(env6, None, dep_named_schema, process.new_ref())
  assert env.target_view(env7, dep_default)
    == Ok(dict.from_list([#("k", id_default)]))
  assert env.target_view(env7, dep_named)
    == Ok(dict.from_list([#("k", id_named)]))
}
