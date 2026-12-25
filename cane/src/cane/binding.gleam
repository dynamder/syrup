//// Symbol-table primitives: keys, values, namespaces, and key schemas.

import gleam/dynamic.{type Dynamic}

pub type Key =
  String

pub type Value =
  Dynamic

pub type Namespace =
  String

pub const default_namespace: Namespace = "default"

pub type KeySchema {
  KeySchema(namespace: Namespace, name: Key, ops: List(String))
}

pub fn key_schema(
  namespace: Namespace,
  name: Key,
  ops: List(String),
) -> KeySchema {
  KeySchema(namespace:, name:, ops:)
}
