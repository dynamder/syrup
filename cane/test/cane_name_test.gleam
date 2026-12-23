import cane/model/identity
import cane/model/values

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

pub fn service_key_validation_test() {
  let assert Ok(key) = identity.key("ns/a")
  assert identity.key_to_string(key) == "ns/a"
  assert identity.key("noslash") == Error(identity.InvalidKey(raw: "noslash"))
  assert identity.key("/a") == Error(identity.InvalidKey(raw: "/a"))
  assert identity.key("ns/") == Error(identity.InvalidKey(raw: "ns/"))
  assert identity.key("ns/a b") == Error(identity.InvalidKey(raw: "ns/a b"))
}

pub fn value_roundtrip_test() {
  assert values.new("hello") |> values.to_string == "hello"
  assert values.new("") |> values.to_string == ""
}
