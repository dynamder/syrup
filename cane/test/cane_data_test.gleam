import cane/bindings
import cane/context
import cane/env
import cane/instance_name
import cane/iterator
import cane/providers
import cane/table
import cane/undo.{Custom, Restore, Withdraw}
import cane/update
import gleam/dict
import gleam/option.{None}
import support/fixtures

pub fn undo_apply_test() {
  let original = fixtures.table([#("ns/a", "1")])
  assert undo.apply(original, Withdraw(fixtures.key("ns/a"))) == dict.new()
  assert undo.apply(
      dict.new(),
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
    )
    == original
  assert undo.apply(original, Custom("noop")) == original
  assert undo.apply_all(fixtures.table([#("ns/a", "2")]), [
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
    ])
    == fixtures.table([#("ns/a", "1")])
  assert undo.apply_all(fixtures.table([#("ns/a", "2")]), [
      Restore(fixtures.key("ns/a"), fixtures.value("1")),
      Withdraw(fixtures.key("ns/a")),
    ])
    == dict.new()
}

pub fn update_and_bindings_test() {
  let provides = fixtures.keys(["ns/a"])
  let assert Ok(update) = update.new(provides, fixtures.table([#("ns/a", "1")]))
  assert update.matches_provides(update, provides)
  assert bindings.table(bindings.from_update(update))
    == fixtures.table([#("ns/a", "1")])
  assert dict.is_empty(bindings.table(bindings.empty(provides)))
  assert case update.new(provides, fixtures.table([#("ns/b", "1")])) {
    Ok(_) -> False
    Error(update.UndeclaredKey(key: key)) -> key == fixtures.key("ns/b")
  }
}

pub fn iterator_owner_and_termination_test() {
  let ctx =
    context.new(
      fixtures.name("a"),
      bindings.empty([]),
      providers.empty(),
      dict.new(),
    )
  let done = iterator.done() |> iterator.owned_by(fixtures.name("a"))
  assert iterator.next(done, ctx) == None
}

pub fn env_generated_name_test() {
  let #(env_state, generated) = env.next_name(env.empty())
  assert env_state.next_generated == 1
  assert instance_name.to_string(generated) == "$0"
  assert env.find(env_state, generated) == None
}

pub fn table_sorted_keys_test() {
  let t = fixtures.table([#("ns/z", "1"), #("ns/a", "2")])
  assert table.sorted_keys(t) == [fixtures.key("ns/a"), fixtures.key("ns/z")]
}
