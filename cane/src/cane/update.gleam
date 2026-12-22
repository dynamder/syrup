import cane/service_key.{type ServiceKey}
import cane/table.{type Table}
import gleam/dict
import gleam/list

/// δ：一次迭代写下的完整新 bindings（不是补丁）。
/// 不透明，保证 dom(table) ⊆ provides 只能经 `new` 成立。
pub opaque type Update {
  Update(provides: List(ServiceKey), table: Table)
}

/// Def 48 p31：表的键越出组件声明的 provides（dom(σ_n) ⊆ p_n 被破坏）。
pub type UndeclaredKey {
  UndeclaredKey(key: ServiceKey)
}

fn in_list(items: List(a), item: a) -> Bool {
  list.any(items, fn(x) { x == item })
}

/// 构造即校验：表的键集必须是 provides 的子集，否则返回 `UndeclaredKey`。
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

/// 本次更新记录声明的 provides 列表。
pub fn provides(update: Update) -> List(ServiceKey) {
  case update {
    Update(provides, _) -> provides
  }
}

/// 本次更新写下的完整表（不是补丁）。
pub fn table(update: Update) -> Table {
  case update {
    Update(_, table) -> table
  }
}

/// 判断本更新记录的 provides 与给定 provides 是否集合相等。
pub fn matches_provides(update: Update, provides: List(ServiceKey)) -> Bool {
  let recorded = case update {
    Update(recorded_provides, _) -> recorded_provides
  }
  let forward = list.all(recorded, fn(key) { in_list(provides, key) })
  forward && list.all(provides, fn(key) { in_list(recorded, key) })
}
