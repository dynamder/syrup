import cane/kernel/env
import cane/model/changes.{Custom, Restore, Withdraw}
import cane/model/effect
import cane/model/identity
import cane/model/values
import gleam/dict
import gleam/option.{None, Some}
import support/fixtures

pub fn undo_apply_test() {
  let original = fixtures.table([#("ns/a", "1")])
  assert dict.is_empty(changes.apply(original, Withdraw(fixtures.key("ns/a"))))
  let restored =
    changes.apply(
      dict.new(),
      Restore(fixtures.key("ns/a"), fixtures.entry("1")),
    )
  assert fixtures.read_table(restored) == fixtures.read_table(original)
  let custom = changes.apply(original, Custom(fn() { Nil }))
  assert fixtures.read_table(custom) == fixtures.read_table(original)
  let changed = fixtures.table([#("ns/a", "2")])
  let restored_one =
    changes.apply_all(changed, [
      Restore(fixtures.key("ns/a"), fixtures.entry("1")),
    ])
  assert fixtures.read_table(restored_one)
    == fixtures.read_table(fixtures.table([#("ns/a", "1")]))
  assert dict.is_empty(
    changes.apply_all(changed, [
      Restore(fixtures.key("ns/a"), fixtures.entry("1")),
      Withdraw(fixtures.key("ns/a")),
    ]),
  )
}

pub fn service_table_validation_test() {
  let provides = fixtures.keys(["ns/a"])
  let raw = fixtures.table([#("ns/a", "1")])
  let assert Ok(table) = values.verify(provides, raw)
  assert fixtures.read_table(values.to_raw(table)) == fixtures.read_table(raw)
  assert dict.is_empty(values.to_raw(values.empty_service_table()))
  assert case values.verify(provides, fixtures.table([#("ns/b", "1")])) {
    Ok(_) -> False
    Error(values.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
  let assert Ok(updated) =
    values.set_entry(provides, table, fixtures.key("ns/a"), fixtures.entry("2"))
  let assert Some(stored) =
    values.lookup(values.to_raw(updated), fixtures.key("ns/a"))
  assert fixtures.read(stored) == fixtures.value("2")
  assert case
    values.set_entry(provides, table, fixtures.key("ns/b"), fixtures.entry("2"))
  {
    Ok(_) -> False
    Error(values.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
  assert values.has_key(values.to_raw(updated), fixtures.key("ns/a"))
  assert !values.has_key(values.to_raw(updated), fixtures.key("ns/b"))
}

pub fn iterator_owner_and_termination_test() {
  let done = effect.done() |> effect.owned_by(fixtures.id("a"))
  assert effect.next(done, fixtures.id("a")) == Ok(None)
  assert effect.next(effect.done(), fixtures.id("a"))
    == Error(effect.IteratorNotBound)
  assert effect.next(done, fixtures.id("b"))
    == Error(effect.OwnerMismatch(
      expected: fixtures.id("a"),
      actual: fixtures.id("b"),
    ))
}

pub fn env_generated_name_test() {
  let #(env_state, generated) = env.next_name(env.empty(), fixtures.global())
  assert env.node(env_state, fixtures.global()).next_generated == 1
  assert identity.name_to_string(generated) == "$0"
  assert env.find(env_state, identity.instance_id(fixtures.global(), generated))
    == None
}

pub fn table_sorted_keys_test() {
  let t = fixtures.table([#("ns/z", "1"), #("ns/a", "2")])
  assert values.sorted_keys(t) == [fixtures.key("ns/a"), fixtures.key("ns/z")]
}
