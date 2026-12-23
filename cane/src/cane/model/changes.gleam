import cane/model/identity.{type ServiceKey}
import cane/model/values.{type ServiceValue, type Table}
import gleam/dict
import gleam/list

/// 一次迭代写下的完整新绑定表（`provides` + `table`）。
/// 不透明，保证 `dom(table) ⊆ provides` 只能经 `new` 或 `empty` 成立。
pub opaque type Update {
  Update(provides: List(ServiceKey), table: Table)
}

/// 表的键越出实例声明的 provides。
pub type UndeclaredKey {
  UndeclaredKey(key: ServiceKey)
}

fn in_list(items: List(a), item: a) -> Bool {
  list.any(items, fn(x) { x == item })
}

/// 构造即校验：表的键集必须是 provides 的子集。
pub fn new(
  provides: List(ServiceKey),
  table: Table,
) -> Result(Update, UndeclaredKey) {
  let undeclared =
    dict.to_list(table)
    |> list.find(fn(entry) { !in_list(provides, entry.0) })
  case undeclared {
    Ok(entry) -> Error(UndeclaredKey(key: entry.0))
    Error(Nil) -> Ok(Update(provides: provides, table: table))
  }
}

/// 空绑定表，保留实例声明的 provides。
pub fn empty(provides: List(ServiceKey)) -> Update {
  Update(provides: provides, table: dict.new())
}

/// 绑定记录的 provides 列表。
pub fn provides(update: Update) -> List(ServiceKey) {
  case update {
    Update(provides, _) -> provides
  }
}

/// 绑定表本身。
pub fn table(update: Update) -> Table {
  case update {
    Update(_, table) -> table
  }
}

/// 判断绑定记录的 provides 与给定 provides 是否集合相等。
pub fn matches_provides(update: Update, provides: List(ServiceKey)) -> Bool {
  let recorded = case update {
    Update(recorded_provides, _) -> recorded_provides
  }
  let forward = list.all(recorded, fn(key) { in_list(provides, key) })
  forward && list.all(provides, fn(key) { in_list(recorded, key) })
}

/// 一步迭代的撤回见证，也是 undo 栈的元素。
pub type Undo {
  Withdraw(ServiceKey)
  Restore(ServiceKey, ServiceValue)
  Custom(String)
}

/// 本撤回会写到的键。
pub fn written_keys(undo: Undo) -> List(ServiceKey) {
  case undo {
    Withdraw(key) -> [key]
    Restore(key, _) -> [key]
    Custom(_) -> []
  }
}

/// 按一条撤回记录复原表。
pub fn apply(table: Table, undo: Undo) -> Table {
  case undo {
    Withdraw(key) -> dict.delete(table, key)
    Restore(key, value) -> dict.insert(table, key, value)
    Custom(_) -> table
  }
}

/// 按栈顺序应用全部撤回记录。
pub fn apply_all(table: Table, undo_stack: List(Undo)) -> Table {
  list.fold(undo_stack, table, apply)
}
