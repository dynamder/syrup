import cane/kernel/env
import cane/model/changes.{Custom, Restore, Withdraw}
import cane/model/effect
import cane/model/identity
import cane/model/values
import gleam/dict
import gleam/option.{None}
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

pub fn update_and_empty_table_test() {
  let provides = fixtures.keys(["ns/a"])
  let assert Ok(update) =
    changes.new(provides, fixtures.table([#("ns/a", "1")]))
  assert changes.matches_provides(update, provides)
  assert changes.table(update) == fixtures.table([#("ns/a", "1")])
  assert dict.is_empty(changes.table(changes.empty(provides)))
  assert case changes.new(provides, fixtures.table([#("ns/b", "1")])) {
    Ok(_) -> False
    Error(changes.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
}

pub fn iterator_owner_and_termination_test() {
  let ctx =
    effect.new(fixtures.name("a"), dict.new(), values.empty(), dict.new())
  let done = effect.done() |> effect.owned_by(fixtures.name("a"))
  assert effect.next(done, ctx) == None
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
