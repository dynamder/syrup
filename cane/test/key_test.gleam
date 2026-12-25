import cane/key.{
  default_namespace, key_schema, named_namespace, namespace_label,
  scope_key_schema,
}

pub fn namespace_validation_and_labels_test() -> Nil {
  assert namespace_label(default_namespace()) == "default"
  assert named_namespace("") == Error("namespace name must not be empty")
  assert named_namespace("   ") == Error("namespace name must not be empty")
  let assert Ok(tenant) = named_namespace("  tenant  ")
  assert namespace_label(tenant) == "tenant"
  assert named_namespace("default") == Error("namespace cannot named default")
  assert named_namespace("  default  ")
    == Error("namespace cannot named default")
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
