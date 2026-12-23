import cane/bindings
import cane/context
import cane/instance.{Inactive, Instance as InstanceCtor, Root}
import cane/instance_name
import cane/iterator.{Yield}
import cane/service_key
import cane/service_value
import cane/state
import cane/table
import cane/undo
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{None, Some}

fn key(raw: String) -> service_key.ServiceKey {
  let assert Ok(key) = service_key.new(raw)
  key
}

fn keys(raws: List(String)) -> List(service_key.ServiceKey) {
  list.map(raws, key)
}

fn name(raw: String) -> instance_name.InstanceName {
  let assert Ok(name) = instance_name.new(raw)
  name
}

fn val(raw: String) -> service_value.ServiceValue {
  service_value.new(raw)
}

fn table(entries: List(#(String, String))) -> table.Table {
  dict.from_list(list.map(entries, fn(entry) { #(key(entry.0), val(entry.1)) }))
}

fn resolution(entries: List(#(String, String))) -> table.Resolution {
  dict.from_list(
    list.map(entries, fn(entry) { #(key(entry.0), name(entry.1)) }),
  )
}

fn context_for(owner: instance_name.InstanceName) -> context.Context {
  context.new(owner, bindings.empty(keys(["ns/a"])), dict.new(), dict.new())
}

pub fn table_sorted_keys_test() {
  let t = table([#("ns/b", "2"), #("ns/a", "1")])
  let sorted = table.sorted_keys(t) |> list.map(service_key.to_string)
  assert sorted == ["ns/a", "ns/b"]
}

pub fn undo_written_keys_test() {
  assert undo.written_keys(undo.Withdraw(key("ns/a"))) == [key("ns/a")]
  assert undo.written_keys(undo.Restore(key("ns/b"), val("2"))) == [key("ns/b")]
  assert undo.written_keys(undo.Custom("noop")) == []
}

pub fn update_rejects_undeclared_key_test() {
  let result = update.new(keys(["ns/a"]), table([#("ns/b", "x")]))
  assert result == Error(update.UndeclaredKey(key("ns/b")))
}

pub fn update_accepts_declared_keys_test() {
  let provides = keys(["ns/a", "ns/b"])
  let t = table([#("ns/a", "1"), #("ns/b", "2")])
  let assert Ok(u) = update.new(provides, t)
  assert update.provides(u) == provides
  assert update.table(u) == t
  assert update.matches_provides(u, provides)
  assert !update.matches_provides(u, keys(["ns/a"]))
  let assert Ok(empty_update) = update.new(provides, dict.new())
  assert update.table(empty_update) == dict.new()
}

pub fn bindings_from_update_roundtrip_test() {
  let provides = keys(["ns/a", "ns/b"])
  let t = table([#("ns/a", "1"), #("ns/b", "2")])
  let assert Ok(u) = update.new(provides, t)
  let b = bindings.from_update(u)
  assert bindings.provides(b) == provides
  assert bindings.table(b) == t
}

pub fn bindings_empty_test() {
  let provides = keys(["ns/a"])
  let b = bindings.empty(provides)
  assert bindings.provides(b) == provides
  assert bindings.table(b) == dict.new()
}

pub fn context_accessors_test() {
  let owner = name("ctx")
  let b = bindings.empty(keys(["ns/a"]))
  let r = resolution([#("ns/a", "prov")])
  let ctx = context.new(owner, b, r, dict.new())
  assert context.name(ctx) == owner
  assert bindings.provides(context.bindings(ctx)) == keys(["ns/a"])
  assert bindings.table(context.bindings(ctx)) == dict.new()
  assert context.resolution(ctx) == r
}

pub fn iterator_yield_chain_test() {
  let owner = name("owner")
  let ctx = context_for(owner)
  let provides = keys(["ns/a"])
  let first_table = table([#("ns/a", "1")])
  let second_table = table([#("ns/a", "2")])
  let assert Ok(first_update) = update.new(provides, first_table)
  let assert Ok(second_update) = update.new(provides, second_table)
  let terminal =
    iterator.from_fn(fn(_ctx) { None })
    |> iterator.owned_by(owner)
  let second =
    iterator.from_fn(fn(_ctx) {
      Some(Yield(
        update: second_update,
        undo: undo.Custom("second"),
        next: terminal,
      ))
    })
    |> iterator.owned_by(owner)
  let first =
    iterator.from_fn(fn(_ctx) {
      Some(Yield(update: first_update, undo: undo.Custom("first"), next: second))
    })
    |> iterator.owned_by(owner)
  case iterator.next(first, ctx) {
    Some(Yield(got_update, got_undo, next)) -> {
      assert update.table(got_update) == first_table
      assert update.provides(got_update) == provides
      assert update.matches_provides(got_update, provides)
      assert got_undo == undo.Custom("first")
      case iterator.next(next, ctx) {
        Some(Yield(next_update, next_undo, after)) -> {
          assert update.table(next_update) == second_table
          assert next_undo == undo.Custom("second")
          assert iterator.next(after, ctx) == None
        }
        _ -> panic as "expected second yield"
      }
    }
    _ -> panic as "expected first yield"
  }
}

pub fn iterator_done_returns_none_test() {
  let owner = name("owner")
  let ctx = context_for(owner)
  let finished = iterator.done() |> iterator.owned_by(owner)
  assert iterator.next(finished, ctx) == None
}

pub fn iterator_raise_test() {
  let owner = name("owner")
  let ctx = context_for(owner)
  let failing =
    iterator.from_fn(fn(_ctx) { Some(iterator.Raise("boom")) })
    |> iterator.owned_by(owner)
  case iterator.next(failing, ctx) {
    Some(iterator.Raise(reason)) -> {
      assert reason == "boom"
    }
    _ -> panic as "expected raise"
  }
}

pub fn state_empty_and_lookup_test() {
  let empty = state.empty()
  assert empty.next_generated == 0
  assert dict.is_empty(empty.instances)
  assert empty.unowned == dict.new()
  assert state.lookup(empty, name("missing"))
    == Error(state.UnknownInstance(name: name("missing")))

  let instance =
    InstanceCtor(
      deps: [],
      provides: [],
      effect: iterator.done(),
      parent: Root,
      bindings: bindings.empty([]),
      retired: False,
      outcome: None,
      state: Inactive,
    )
  let filled =
    state.State(
      instances: dict.from_list([#(name("known"), instance)]),
      unowned: dict.new(),
      next_generated: 3,
    )
  assert filled.next_generated == 3
  let assert Ok(found) = state.lookup(filled, name("known"))
  assert found.retired == False
  assert state.lookup(filled, name("missing"))
    == Error(state.UnknownInstance(name: name("missing")))
}
