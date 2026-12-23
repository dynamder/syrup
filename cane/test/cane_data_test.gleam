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
  assert changes.apply(original, Withdraw(fixtures.key("ns/a"))) == dict.new()
  assert changes.apply(
      dict.new(),
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
    )
    == original
  assert changes.apply(original, Custom("noop")) == original
  assert changes.apply_all(fixtures.table([#("ns/a", "2")]), [
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
    ])
    == fixtures.table([#("ns/a", "1")])
  assert changes.apply_all(fixtures.table([#("ns/a", "2")]), [
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
      Withdraw(fixtures.key("ns/a")),
    ])
    == dict.new()
}

pub fn service_table_validation_test() {
  let provides = fixtures.keys(["ns/a"])
  let raw = fixtures.table([#("ns/a", "1")])
  let assert Ok(table) = values.verify(provides, raw)
  assert values.to_raw(table) == raw
  assert dict.is_empty(values.to_raw(values.empty_service_table()))
  assert case values.verify(provides, fixtures.table([#("ns/b", "1")])) {
    Ok(_) -> False
    Error(values.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
  let assert Ok(updated) =
    values.set_value(provides, table, fixtures.key("ns/a"), fixtures.value("2"))
  assert values.to_raw(updated) == fixtures.table([#("ns/a", "2")])
  assert case
    values.set_value(provides, table, fixtures.key("ns/b"), fixtures.value("2"))
  {
    Ok(_) -> False
    Error(values.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
  assert values.get(values.view(updated), fixtures.key("ns/a"))
    == Some(fixtures.value("2"))
  assert values.has_key(values.view(updated), fixtures.key("ns/a"))
  assert !values.has_key(values.view(updated), fixtures.key("ns/b"))
}

pub fn iterator_owner_and_termination_test() {
  let ctx =
    effect.new(
      fixtures.name("a"),
      fixtures.empty_view(),
      values.empty_providers(),
      fixtures.empty_view(),
    )
  let done = effect.done() |> effect.owned_by(fixtures.name("a"))
  assert effect.next(done, ctx) == Ok(None)
}

pub fn env_generated_name_test() {
  let #(env_state, generated) = env.next_name(env.empty())
  assert env_state.next_generated == 1
  assert identity.name_to_string(generated) == "$0"
  assert env.find(env_state, generated) == None
}

pub fn table_sorted_keys_test() {
  let t = fixtures.table([#("ns/z", "1"), #("ns/a", "2")])
  assert values.sorted_keys(t) == [fixtures.key("ns/a"), fixtures.key("ns/z")]
}
