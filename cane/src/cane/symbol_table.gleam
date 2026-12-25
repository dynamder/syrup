//// Symbol-table primitives and table abstraction: namespaces, keys, key
//// schemas, and provider claims/publications. Values are never stored here.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/string

pub type Key =
  String

pub type Value =
  Dynamic

pub type Bindings =
  Dict(Key, Value)

pub type DependencyProviders(provider) =
  Dict(Key, provider)

/// Key resolution scope. `Default` and `Named("default")` are distinct scopes
/// even though both display as `"default"`.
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

/// Tracks provider claims and publications by `(Namespace, Key)`.
pub opaque type SymbolTable(provider) {
  SymbolTable(
    published: Dict(ScopedKey, provider),
    claims: Dict(ScopedKey, provider),
  )
}

pub fn new_table() -> SymbolTable(provider) {
  SymbolTable(published: dict.new(), claims: dict.new())
}

fn first_conflict(
  table: SymbolTable(provider),
  provider: provider,
  namespace: Namespace,
  keys: List(Key),
) -> Result(Nil, Key) {
  case keys {
    [] -> Ok(Nil)
    [key, ..rest] ->
      case dict.get(table.claims, ScopedKey(namespace:, key:)) {
        Ok(owner) ->
          case owner == provider {
            True -> first_conflict(table, provider, namespace, rest)
            False -> Error(key)
          }
        Error(_) -> first_conflict(table, provider, namespace, rest)
      }
  }
}

pub fn claims_available(
  table: SymbolTable(provider),
  provider: provider,
  namespace: Namespace,
  keys: List(Key),
) -> Bool {
  case first_conflict(table, provider, namespace, keys) {
    Ok(_) -> True
    Error(_) -> False
  }
}

/// Claims all `keys` for `provider`; returns the first conflicting key.
pub fn claim(
  table: SymbolTable(provider),
  provider: provider,
  namespace: Namespace,
  keys: List(Key),
) -> Result(SymbolTable(provider), Key) {
  case first_conflict(table, provider, namespace, keys) {
    Error(conflict) -> Error(conflict)
    Ok(_) -> {
      let claims =
        list.fold(
          keys,
          table.claims,
          fn(acc: Dict(ScopedKey, provider), key: Key) -> Dict(
            ScopedKey,
            provider,
          ) {
            dict.insert(acc, ScopedKey(namespace:, key:), provider)
          },
        )
      Ok(SymbolTable(..table, claims: claims))
    }
  }
}

pub fn publish(
  table: SymbolTable(provider),
  provider: provider,
  namespace: Namespace,
  keys: List(Key),
) -> SymbolTable(provider) {
  let published =
    list.fold(
      keys,
      table.published,
      fn(acc: Dict(ScopedKey, provider), key: Key) -> Dict(ScopedKey, provider) {
        dict.insert(acc, ScopedKey(namespace:, key:), provider)
      },
    )
  SymbolTable(..table, published: published)
}

pub fn withdraw_provider(
  table: SymbolTable(provider),
  provider: provider,
) -> SymbolTable(provider) {
  let keep = fn(_key: ScopedKey, owner: provider) -> Bool { owner != provider }
  SymbolTable(
    published: dict.filter(table.published, keep),
    claims: dict.filter(table.claims, keep),
  )
}

pub fn resolve(
  table: SymbolTable(provider),
  namespace: Namespace,
  deps: List(Key),
) -> Result(Dict(Key, provider), Nil) {
  list.try_fold(
    deps,
    dict.new(),
    fn(acc: Dict(Key, provider), key: Key) -> Result(Dict(Key, provider), Nil) {
      case dict.get(table.published, ScopedKey(namespace:, key:)) {
        Error(_) -> Error(Nil)
        Ok(provider) -> Ok(dict.insert(acc, key, provider))
      }
    },
  )
}

pub fn provider_of(
  table: SymbolTable(provider),
  namespace: Namespace,
  key: Key,
) -> Result(provider, Nil) {
  dict.get(table.published, ScopedKey(namespace:, key:))
}

pub fn is_published(
  table: SymbolTable(provider),
  namespace: Namespace,
  key: Key,
  provider: provider,
) -> Bool {
  case dict.get(table.published, ScopedKey(namespace:, key:)) {
    Ok(owner) -> owner == provider
    Error(_) -> False
  }
}
