import cane/model/identity
import cane/model/values
import gleam/dynamic

pub fn instance_name_accepts_plain_name_test() {
  let assert Ok(name) = identity.name("a")
  assert identity.name_to_string(name) == "a"
}

pub fn instance_name_rejects_dollar_prefix_test() {
  assert identity.name("$x") == Error(identity.InvalidName(raw: "$x"))
}

pub fn instance_name_rejects_empty_test() {
  assert identity.name("") == Error(identity.InvalidName(raw: ""))
}

pub fn instance_name_generated_test() {
  let generated = identity.generated(0)
  assert identity.name_to_string(generated) == "$0"
  assert identity.generated(0) != identity.generated(1)
  let raw = identity.name_to_string(generated)
  let assert Error(identity.InvalidName(got)) = identity.name(raw)
  assert got == "$0"
}

pub fn namespace_validation_test() {
  let assert Ok(ns) = identity.namespace("alpha")
  assert identity.namespace_to_string(ns) == "alpha"
  assert !identity.is_global(ns)
  assert identity.namespace("") == Error(identity.InvalidNamespace(raw: ""))
  assert identity.namespace("$x") == Error(identity.InvalidNamespace(raw: "$x"))
  let global_ns = identity.global()
  assert identity.is_global(global_ns)
  assert identity.namespace_to_string(global_ns) == "$global"
}

pub fn instance_id_parts_test() {
  let assert Ok(ns) = identity.namespace("alpha")
  let assert Ok(name) = identity.name("worker")
  let id = identity.instance_id(ns, name)
  assert identity.id_namespace(id) == ns
  assert identity.id_name(id) == name
}

pub fn service_key_validation_test() {
  let assert Ok(key) = identity.key("ns/a")
  assert identity.key_to_string(key) == "ns/a"
  assert identity.key("noslash") == Error(identity.InvalidKey(raw: "noslash"))
  assert identity.key("/a") == Error(identity.InvalidKey(raw: "/a"))
  assert identity.key("ns/") == Error(identity.InvalidKey(raw: "ns/"))
  assert identity.key("ns/a b") == Error(identity.InvalidKey(raw: "ns/a b"))
}

pub fn value_roundtrip_test() {
  let value: values.Value = dynamic.string("hello")
  let entry: values.ServiceEntry = fn(_metadata) { value }
  assert entry([]) == dynamic.string("hello")
  assert entry([dynamic.int(1)]) == dynamic.string("hello")
}
