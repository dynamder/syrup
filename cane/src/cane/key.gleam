//// Symbol identity and contracts: keys, namespaces, scoped keys, and schemas.

import gleam/string

pub type Key =
  String

/// Key resolution scope. `Named` names are validated; `"default"` is reserved
/// for the built-in `Default` scope and cannot be created via `named_namespace`.
pub opaque type Namespace {
  Default
  Named(String)
}

pub fn default_namespace() -> Namespace {
  Default
}

pub fn named_namespace(name: String) -> Result(Namespace, String) {
  case string.trim(name) {
    "" -> Error("namespace name must not be empty")
    "default" -> Error("namespace cannot named default")
    trimmed -> Ok(Named(trimmed))
  }
}

/// Display-only label; never use it as a scope identity.
pub fn namespace_label(namespace: Namespace) -> String {
  case namespace {
    Default -> "default"
    Named(name) -> name
  }
}

pub type ScopedKey {
  ScopedKey(namespace: Namespace, key: Key)
}

pub type KeySchema {
  KeySchema(namespace: Namespace, name: Key, ops: List(String))
}

pub fn key_schema(
  namespace: Namespace,
  name: Key,
  ops: List(String),
) -> Result(KeySchema, String) {
  case string.trim(name) {
    "" -> Error("key name must not be empty")
    key -> Ok(KeySchema(namespace:, name: key, ops:))
  }
}

/// Returns `key_schema` scoped in `namespace` with the same key and ops.
pub fn scope_key_schema(
  key_schema: KeySchema,
  namespace: Namespace,
) -> KeySchema {
  KeySchema(..key_schema, namespace:)
}
