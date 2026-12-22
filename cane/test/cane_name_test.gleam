import cane/instance_name
import cane/service_key
import cane/service_value

pub fn instance_name_accepts_plain_name_test() {
  let assert Ok(name) = instance_name.new("a")
  assert instance_name.to_string(name) == "a"
}

pub fn instance_name_rejects_dollar_prefix_test() {
  assert instance_name.new("$x") == Error(instance_name.InvalidName(raw: "$x"))
}

pub fn instance_name_rejects_empty_test() {
  assert instance_name.new("") == Error(instance_name.InvalidName(raw: ""))
}

pub fn instance_name_generated_test() {
  assert instance_name.generated(0) |> instance_name.to_string == "$0"
  assert instance_name.generated(0) != instance_name.generated(1)
  let raw = instance_name.generated(0) |> instance_name.to_string
  let assert Error(instance_name.InvalidName(got)) = instance_name.new(raw)
  assert got == "$0"
}

pub fn service_key_validation_test() {
  let assert Ok(key) = service_key.new("ns/a")
  assert service_key.to_string(key) == "ns/a"
  assert service_key.new("noslash")
    == Error(service_key.InvalidKey(raw: "noslash"))
  assert service_key.new("/a") == Error(service_key.InvalidKey(raw: "/a"))
  assert service_key.new("ns/") == Error(service_key.InvalidKey(raw: "ns/"))
  assert service_key.new("ns/a b")
    == Error(service_key.InvalidKey(raw: "ns/a b"))
}

pub fn value_roundtrip_test() {
  assert service_value.new("hello") |> service_value.to_string == "hello"
  assert service_value.new("") |> service_value.to_string == ""
}
