import cane/symbol_table.{type OperationHandler, type Value}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import support

fn set_handler(
  arg: Dynamic,
  _current: Option(Value),
) -> Result(#(Value, Dynamic), String) {
  case support.decode_string(arg) {
    Ok(text) -> Ok(#(dynamic.string(text), dynamic.string("set")))
    Error(_) -> Error("bad arg")
  }
}

fn read_handler(
  _arg: Dynamic,
  current: Option(Value),
) -> Result(#(Value, Dynamic), String) {
  case current {
    Some(value) -> Ok(#(value, value))
    None -> Error("binding missing")
  }
}

fn fail_handler(
  _arg: Dynamic,
  _current: Option(Value),
) -> Result(#(Value, Dynamic), String) {
  Error("rejected")
}

fn operations() -> Dict(String, OperationHandler) {
  dict.from_list([
    #("set", set_handler),
    #("read", read_handler),
    #("fail", fail_handler),
  ])
}

pub fn bind_get_value_and_duplicate_test() -> Nil {
  let table = symbol_table.empty()
  assert symbol_table.get(table, "k") == Error(Nil)
  assert symbol_table.value(table, "k") == Error(Nil)
  assert !symbol_table.has_key(table, "k")
  let assert Ok(bound) =
    symbol_table.bind(table, "k", dynamic.string("v0"), operations())
  assert symbol_table.has_key(bound, "k")
  let assert Ok(binding) = symbol_table.get(bound, "k")
  assert support.decode_string(binding.value) == Ok("v0")
  assert dict.has_key(binding.operations, "set")
  let assert Ok(value) = symbol_table.value(bound, "k")
  assert support.decode_string(value) == Ok("v0")
  assert symbol_table.bind(bound, "k", dynamic.string("v1"), dict.new())
    == Error("binding already exists: k")
}

pub fn call_updates_binding_and_returns_previous_and_outcome_test() -> Nil {
  let assert Ok(table) =
    symbol_table.bind(
      symbol_table.empty(),
      "k",
      dynamic.string("v0"),
      operations(),
    )
  let assert Ok(#(updated, previous, outcome)) =
    symbol_table.call(table, "k", "set", dynamic.string("v1"))
  let assert Some(previous_value) = previous
  assert support.decode_string(previous_value) == Ok("v0")
  assert support.decode_string(outcome) == Ok("set")
  let assert Ok(new_value) = symbol_table.value(updated, "k")
  assert support.decode_string(new_value) == Ok("v1")
  let assert Ok(original_value) = symbol_table.value(table, "k")
  assert support.decode_string(original_value) == Ok("v0")
  let assert Ok(#(read_table, read_previous, read_outcome)) =
    symbol_table.call(updated, "k", "read", dynamic.nil())
  let assert Some(read_previous_value) = read_previous
  assert support.decode_string(read_previous_value) == Ok("v1")
  assert support.decode_string(read_outcome) == Ok("v1")
  let assert Ok(read_value) = symbol_table.value(read_table, "k")
  assert support.decode_string(read_value) == Ok("v1")
}

pub fn call_errors_are_explicit_test() -> Nil {
  let table = symbol_table.empty()
  assert symbol_table.call(table, "missing", "set", dynamic.string("x"))
    == Error("binding missing")
  let assert Ok(bound) =
    symbol_table.bind(table, "k", dynamic.string("v0"), operations())
  assert symbol_table.call(bound, "k", "unknown", dynamic.string("x"))
    == Error("operation handler missing")
  assert symbol_table.call(bound, "k", "fail", dynamic.string("x"))
    == Error("rejected")
  let assert Ok(no_ops) =
    symbol_table.bind(table, "plain", dynamic.string("v0"), dict.new())
  assert symbol_table.call(no_ops, "plain", "set", dynamic.string("x"))
    == Error("operation handler missing")
  let assert Ok(still) = symbol_table.value(bound, "k")
  assert support.decode_string(still) == Ok("v0")
}

pub fn unbind_and_keys_test() -> Nil {
  let assert Ok(table) =
    symbol_table.bind(
      symbol_table.empty(),
      "a",
      dynamic.string("v"),
      dict.new(),
    )
  let assert Ok(table) =
    symbol_table.bind(table, "b", dynamic.string("w"), dict.new())
  let keys = symbol_table.keys(table)
  assert list.length(keys) == 2
  assert list.contains(keys, "a")
  assert list.contains(keys, "b")
  let reduced = symbol_table.unbind(table, "a")
  assert !symbol_table.has_key(reduced, "a")
  assert symbol_table.has_key(reduced, "b")
  assert symbol_table.keys(reduced) == ["b"]
  assert symbol_table.unbind(reduced, "missing") == reduced
}

pub fn rebind_value_preserves_operations_test() -> Nil {
  let assert Ok(table) =
    symbol_table.bind(
      symbol_table.empty(),
      "k",
      dynamic.string("v0"),
      operations(),
    )
  let assert Ok(#(updated, _, _)) =
    symbol_table.call(table, "k", "set", dynamic.string("v1"))
  let assert Ok(rebound) =
    symbol_table.rebind_value(updated, "k", dynamic.string("v0"))
  let assert Ok(value) = symbol_table.value(rebound, "k")
  assert support.decode_string(value) == Ok("v0")
  let assert Ok(#(after_rebind, previous, outcome)) =
    symbol_table.call(rebound, "k", "set", dynamic.string("v2"))
  let assert Some(previous_value) = previous
  assert support.decode_string(previous_value) == Ok("v0")
  assert support.decode_string(outcome) == Ok("set")
  let assert Ok(new_value) = symbol_table.value(after_rebind, "k")
  assert support.decode_string(new_value) == Ok("v2")
}

pub fn rebind_ops_preserves_value_test() -> Nil {
  let assert Ok(table) =
    symbol_table.bind(
      symbol_table.empty(),
      "k",
      dynamic.string("v0"),
      operations(),
    )
  let assert Ok(replaced_ops) =
    symbol_table.rebind_ops(
      table,
      "k",
      dict.from_list([#("read", read_handler)]),
    )
  let assert Ok(value) = symbol_table.value(replaced_ops, "k")
  assert support.decode_string(value) == Ok("v0")
  assert symbol_table.call(replaced_ops, "k", "set", dynamic.string("v1"))
    == Error("operation handler missing")
  let assert Ok(#(after_read, previous, outcome)) =
    symbol_table.call(replaced_ops, "k", "read", dynamic.nil())
  let assert Some(previous_value) = previous
  assert support.decode_string(previous_value) == Ok("v0")
  assert support.decode_string(outcome) == Ok("v0")
  let assert Ok(value_after) = symbol_table.value(after_read, "k")
  assert support.decode_string(value_after) == Ok("v0")
}

pub fn rebind_missing_binding_and_unbind_are_explicit_test() -> Nil {
  let empty = symbol_table.empty()
  assert symbol_table.rebind_value(empty, "k", dynamic.string("v"))
    == Error("binding missing")
  assert symbol_table.rebind_ops(empty, "k", operations())
    == Error("binding missing")
  let assert Ok(table) =
    symbol_table.bind(empty, "k", dynamic.string("v0"), operations())
  let removed = symbol_table.unbind(table, "k")
  assert !symbol_table.has_key(removed, "k")
  assert symbol_table.value(removed, "k") == Error(Nil)
  assert symbol_table.rebind_value(removed, "k", dynamic.string("v"))
    == Error("binding missing")
  assert symbol_table.rebind_ops(removed, "k", operations())
    == Error("binding missing")
}
