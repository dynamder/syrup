import cane/key.{default_namespace, named_namespace}
import cane/provider_index.{type ProviderIndex}
import gleam/dict

pub fn provider_index_claims_publications_and_withdrawal_test() -> Nil {
  let index: ProviderIndex(String) = provider_index.new_providers()
  let ns = default_namespace()
  let assert Ok(claimed) = provider_index.claim(index, "p1", ns, ["a", "b"])
  let assert Ok(_) = provider_index.claim(claimed, "p1", ns, ["a"])
  assert provider_index.claim(claimed, "p2", ns, ["c", "b"]) == Error("b")
  let assert Ok(reclaimed) = provider_index.claim(claimed, "p2", ns, ["c"])
  assert provider_index.claim(reclaimed, "p2", ns, ["a"]) == Error("a")

  let published = provider_index.publish(claimed, "p1", ns, ["a", "b"])
  assert provider_index.resolve(published, ns, ["a", "b"])
    == Ok(dict.from_list([#("a", "p1"), #("b", "p1")]))
  assert provider_index.resolve(published, ns, ["a", "missing"]) == Error(Nil)
  assert provider_index.resolve_optional(published, ns, ["a", "missing"])
    == dict.from_list([#("a", "p1")])
  assert provider_index.resolve_optional(published, ns, ["missing"])
    == dict.new()
  assert provider_index.is_published(published, ns, "b", "p1")
  assert !provider_index.is_published(published, ns, "b", "p2")

  let withdrawn = provider_index.withdraw_provider(published, "p1")
  assert provider_index.resolve(withdrawn, ns, ["a"]) == Error(Nil)
  assert provider_index.resolve_optional(withdrawn, ns, ["a"]) == dict.new()
  assert !provider_index.is_published(withdrawn, ns, "a", "p1")
  let assert Ok(last) = provider_index.claim(withdrawn, "p2", ns, ["a", "b"])
  assert provider_index.claim(last, "p1", ns, ["a"]) == Error("a")
}

pub fn provider_index_namespace_isolation_test() -> Nil {
  let ns_a = default_namespace()
  let assert Ok(ns_b) = named_namespace("tenant-b")
  let index: ProviderIndex(String) = provider_index.new_providers()
  let assert Ok(claimed_a) = provider_index.claim(index, "p1", ns_a, ["k"])
  let assert Ok(claimed_b) = provider_index.claim(claimed_a, "p2", ns_b, ["k"])
  assert provider_index.claim(claimed_b, "p2", ns_a, ["k"]) == Error("k")
  assert provider_index.claim(claimed_b, "p1", ns_b, ["k"]) == Error("k")
  let published_a = provider_index.publish(claimed_b, "p1", ns_a, ["k"])
  let published_b = provider_index.publish(published_a, "p2", ns_b, ["k"])
  assert provider_index.resolve(published_b, ns_a, ["k"])
    == Ok(dict.from_list([#("k", "p1")]))
  assert provider_index.resolve(published_b, ns_b, ["k"])
    == Ok(dict.from_list([#("k", "p2")]))
  assert provider_index.is_published(published_b, ns_a, "k", "p1")
  assert !provider_index.is_published(published_b, ns_a, "k", "p2")
  let withdrawn = provider_index.withdraw_provider(published_b, "p1")
  assert provider_index.resolve(withdrawn, ns_a, ["k"]) == Error(Nil)
  assert provider_index.resolve(withdrawn, ns_b, ["k"])
    == Ok(dict.from_list([#("k", "p2")]))
  let assert Ok(_) = provider_index.claim(withdrawn, "p2", ns_a, ["k"])
  assert provider_index.claim(withdrawn, "p3", ns_b, ["k"]) == Error("k")
}

pub fn restricted_to_keeps_only_listed_keys_test() -> Nil {
  let providers = dict.from_list([#("a", "p1"), #("b", "p2"), #("c", "p1")])
  assert provider_index.restricted_to(providers, ["a", "c"])
    == dict.from_list([#("a", "p1"), #("c", "p1")])
  assert provider_index.restricted_to(providers, []) == dict.new()
  assert provider_index.restricted_to(dict.new(), ["a"]) == dict.new()
}
