//// Typed contracts over keys: bind a namespace, key, KeySchema, and decoder
//// into one generic handle for encoding provides and decoding outcomes.

import cane/effect as eff
import cane/runtime/process
import cane/step_result as sr
import cane/types.{
  type Key, type KeySchema, type Namespace, type Value, KeySchema,
  default_namespace,
}

pub type KeyContract(a) {
  KeyContract(
    namespace: Namespace,
    key: Key,
    schema: KeySchema,
    decode: fn(Value) -> Result(a, String),
  )
}

/// Builds a contract for `key` in `namespace` with its operation names and a
/// decoder for the stored `Value`.
pub fn contract(
  namespace: Namespace,
  key: Key,
  ops: List(String),
  decode: fn(Value) -> Result(a, String),
) -> KeyContract(a) {
  KeyContract(namespace:, key:, schema: KeySchema(name: key, ops: ops), decode:)
}

pub fn default_contract(
  key: Key,
  ops: List(String),
  decode: fn(Value) -> Result(a, String),
) -> KeyContract(a) {
  contract(default_namespace, key, ops, decode)
}

pub fn key_of(contract: KeyContract(a)) -> Key {
  contract.key
}

pub fn namespace_of(contract: KeyContract(a)) -> Namespace {
  contract.namespace
}

pub fn schema_of(contract: KeyContract(a)) -> KeySchema {
  contract.schema
}

/// Builds a typed provider schema in `contract`'s namespace providing the
/// contract's key. Use this for typed providers: `provide` publishes in the
/// component schema's namespace, so the schema namespace must match the
/// contract namespace or the binding lands in the wrong scope.
pub fn schema(
  contract: KeyContract(a),
  name: String,
  deps: List(Key),
  effect: eff.EffectFactory,
) -> eff.ComponentSchema {
  eff.schema_in(contract.namespace, name, deps, [contract.key], effect)
}

/// Encodes `value` as a Provide step for the contract's key. The kernel does
/// not interpret the encoded value. The key is published in the providing
/// component schema's namespace, not the contract's; build typed providers
/// with `schema` (or align `schema_in` with the contract namespace).
pub fn provide(contract: KeyContract(a), value: a) -> eff.Step {
  eff.Provide(contract.key, process.to_dynamic(value))
}

pub fn decode(contract: KeyContract(a), value: Value) -> Result(a, String) {
  contract.decode(value)
}

/// Decodes only a `StepResult::Value` outcome. `Custom`, `Component`, and
/// `Nothing` results are errors so side-effect results are never treated as
/// key values.
pub fn decode_outcome(
  contract: KeyContract(a),
  result: sr.StepResult,
) -> Result(a, String) {
  case result {
    sr.Value(value) -> decode(contract, value)
    sr.Custom(_) -> Error("custom result is not a key value")
    sr.Component(_) -> Error("component result is not a key value")
    sr.Nothing -> Error("missing step result")
  }
}
