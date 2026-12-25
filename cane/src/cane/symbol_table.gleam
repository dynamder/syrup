//// Dynamic-language-style environment: symbol identifier -> Binding(value, operations).

import cane/key.{type Key}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, Some}

pub type Value =
  Dynamic

pub type OperationHandler =
  fn(Dynamic, Option(Value)) -> Result(#(Value, Dynamic), String)

pub type Binding {
  Binding(value: Value, operations: Dict(String, OperationHandler))
}

pub opaque type SymbolTable {
  SymbolTable(bindings: Dict(Key, Binding))
}

pub fn empty() -> SymbolTable {
  SymbolTable(bindings: dict.new())
}

pub fn bind(
  table: SymbolTable,
  key: Key,
  value: Value,
  operations: Dict(String, OperationHandler),
) -> Result(SymbolTable, String) {
  case dict.has_key(table.bindings, key) {
    True -> Error("binding already exists: " <> key)
    False ->
      Ok(
        SymbolTable(bindings: dict.insert(
          table.bindings,
          key,
          Binding(value:, operations:),
        )),
      )
  }
}

pub fn unbind(table: SymbolTable, key: Key) -> SymbolTable {
  SymbolTable(bindings: dict.delete(table.bindings, key))
}

pub fn get(table: SymbolTable, key: Key) -> Result(Binding, Nil) {
  dict.get(table.bindings, key)
}

pub fn value(table: SymbolTable, key: Key) -> Result(Value, Nil) {
  case dict.get(table.bindings, key) {
    Ok(binding) -> Ok(binding.value)
    Error(_) -> Error(Nil)
  }
}

pub fn has_key(table: SymbolTable, key: Key) -> Bool {
  dict.has_key(table.bindings, key)
}

/// Binding keys in arbitrary order; callers sort when order matters.
pub fn keys(table: SymbolTable) -> List(Key) {
  dict.keys(table.bindings)
}

/// Replaces the value of an existing binding while keeping its operations.
pub fn rebind_value(
  table: SymbolTable,
  key: Key,
  value: Value,
) -> Result(SymbolTable, String) {
  case dict.get(table.bindings, key) {
    Error(_) -> Error("binding missing")
    Ok(binding) ->
      Ok(
        SymbolTable(bindings: dict.insert(
          table.bindings,
          key,
          Binding(..binding, value:),
        )),
      )
  }
}

/// Replaces the operations of an existing binding while keeping its value.
pub fn rebind_ops(
  table: SymbolTable,
  key: Key,
  operations: Dict(String, OperationHandler),
) -> Result(SymbolTable, String) {
  case dict.get(table.bindings, key) {
    Error(_) -> Error("binding missing")
    Ok(binding) ->
      Ok(
        SymbolTable(bindings: dict.insert(
          table.bindings,
          key,
          Binding(..binding, operations:),
        )),
      )
  }
}

/// Invokes the binding's `op` handler with `arg` and its current value.
/// Returns the updated table, the previous value, and the outcome.
pub fn call(
  table: SymbolTable,
  key: Key,
  op: String,
  arg: Dynamic,
) -> Result(#(SymbolTable, Option(Value), Dynamic), String) {
  case dict.get(table.bindings, key) {
    Error(_) -> Error("binding missing")
    Ok(binding) ->
      case dict.get(binding.operations, op) {
        Error(_) -> Error("operation handler missing")
        Ok(handler) ->
          case handler(arg, Some(binding.value)) {
            Error(reason) -> Error(reason)
            Ok(#(new_value, outcome)) -> {
              let updated = Binding(..binding, value: new_value)
              Ok(#(
                SymbolTable(bindings: dict.insert(table.bindings, key, updated)),
                Some(binding.value),
                outcome,
              ))
            }
          }
      }
  }
}
