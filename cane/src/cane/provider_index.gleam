//// Distributed provider routing and claims index keyed by scoped key.
//// Binding values and operations live in each component's local SymbolTable.

import cane/key
import gleam/dict.{type Dict}
import gleam/list

pub type DependencyProviders(provider) =
  Dict(key.Key, provider)

/// Tracks provider claims and publications by `(Namespace, Key)`.
pub opaque type ProviderIndex(provider) {
  ProviderIndex(
    published: Dict(key.ScopedKey, provider),
    claims: Dict(key.ScopedKey, provider),
  )
}

pub fn new_providers() -> ProviderIndex(provider) {
  ProviderIndex(published: dict.new(), claims: dict.new())
}

fn first_conflict(
  index: ProviderIndex(provider),
  provider: provider,
  namespace: key.Namespace,
  keys: List(key.Key),
) -> Result(Nil, key.Key) {
  case keys {
    [] -> Ok(Nil)
    [key, ..rest] ->
      case
        dict.get(index.claims, key.ScopedKey(namespace: namespace, key: key))
      {
        Ok(owner) ->
          case owner == provider {
            True -> first_conflict(index, provider, namespace, rest)
            False -> Error(key)
          }
        Error(_) -> first_conflict(index, provider, namespace, rest)
      }
  }
}

/// Claims all `keys` for `provider`; returns the first conflicting key.
pub fn claim(
  index: ProviderIndex(provider),
  provider: provider,
  namespace: key.Namespace,
  keys: List(key.Key),
) -> Result(ProviderIndex(provider), key.Key) {
  case first_conflict(index, provider, namespace, keys) {
    Error(conflict) -> Error(conflict)
    Ok(_) -> {
      let claims =
        list.fold(
          keys,
          index.claims,
          fn(acc: Dict(key.ScopedKey, provider), key: key.Key) -> Dict(
            key.ScopedKey,
            provider,
          ) {
            dict.insert(
              acc,
              key.ScopedKey(namespace: namespace, key: key),
              provider,
            )
          },
        )
      Ok(ProviderIndex(..index, claims: claims))
    }
  }
}

pub fn publish(
  index: ProviderIndex(provider),
  provider: provider,
  namespace: key.Namespace,
  keys: List(key.Key),
) -> ProviderIndex(provider) {
  let published =
    list.fold(
      keys,
      index.published,
      fn(acc: Dict(key.ScopedKey, provider), key: key.Key) -> Dict(
        key.ScopedKey,
        provider,
      ) {
        dict.insert(
          acc,
          key.ScopedKey(namespace: namespace, key: key),
          provider,
        )
      },
    )
  ProviderIndex(..index, published: published)
}

pub fn withdraw_provider(
  index: ProviderIndex(provider),
  provider: provider,
) -> ProviderIndex(provider) {
  let keep = fn(_key: key.ScopedKey, owner: provider) -> Bool {
    owner != provider
  }
  ProviderIndex(
    published: dict.filter(index.published, keep),
    claims: dict.filter(index.claims, keep),
  )
}

pub fn resolve(
  index: ProviderIndex(provider),
  namespace: key.Namespace,
  deps: List(key.Key),
) -> Result(Dict(key.Key, provider), Nil) {
  list.try_fold(
    deps,
    dict.new(),
    fn(acc: Dict(key.Key, provider), dep: key.Key) -> Result(
      Dict(key.Key, provider),
      Nil,
    ) {
      case
        dict.get(index.published, key.ScopedKey(namespace: namespace, key: dep))
      {
        Error(_) -> Error(Nil)
        Ok(provider) -> Ok(dict.insert(acc, dep, provider))
      }
    },
  )
}

pub fn resolve_optional(
  index: ProviderIndex(provider),
  namespace: key.Namespace,
  keys: List(key.Key),
) -> Dict(key.Key, provider) {
  list.fold(
    keys,
    dict.new(),
    fn(acc: Dict(key.Key, provider), dep: key.Key) -> Dict(key.Key, provider) {
      case
        dict.get(index.published, key.ScopedKey(namespace: namespace, key: dep))
      {
        Error(_) -> acc
        Ok(provider) -> dict.insert(acc, dep, provider)
      }
    },
  )
}

pub fn restricted_to(
  providers: DependencyProviders(provider),
  keys: List(key.Key),
) -> DependencyProviders(provider) {
  dict.filter(providers, fn(key: key.Key, _provider: provider) -> Bool {
    list.contains(keys, key)
  })
}

pub fn is_published(
  index: ProviderIndex(provider),
  namespace: key.Namespace,
  key: key.Key,
  provider: provider,
) -> Bool {
  case
    dict.get(index.published, key.ScopedKey(namespace: namespace, key: key))
  {
    Ok(owner) -> owner == provider
    Error(_) -> False
  }
}
