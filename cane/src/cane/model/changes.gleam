import cane/model/identity.{type InstanceName, type ServiceKey}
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

/// 在已有 Update 的表上设置一个键的值，保留原 provides 声明。
pub fn set_value(
  update: Update,
  key: ServiceKey,
  value: ServiceValue,
) -> Result(Update, UndeclaredKey) {
  case in_list(update.provides, key) {
    False -> Error(UndeclaredKey(key: key))
    True -> Ok(Update(update.provides, dict.insert(update.table, key, value)))
  }
}

/// 一次迭代对状态构造的新数据：自身完整新 Update，以及声明的依赖键处的新值。
/// 依赖键的新值落在对应提供者的表上（由内核按 committed providers 定位）。
pub type Change {
  Change(update: Update, dependency_values: List(#(ServiceKey, ServiceValue)))
}

pub fn change(
  update: Update,
  dependency_values: List(#(ServiceKey, ServiceValue)),
) -> Change {
  Change(update: update, dependency_values: dependency_values)
}

pub fn update_only(update: Update) -> Change {
  Change(update: update, dependency_values: [])
}

pub fn update(change: Change) -> Update {
  case change {
    Change(update, _) -> update
  }
}

pub fn dependency_values(change: Change) -> List(#(ServiceKey, ServiceValue)) {
  case change {
    Change(_, dependency_values) -> dependency_values
  }
}

/// 一步迭代的撤回见证，也是 undo 栈的元素。
pub type Undo {
  Withdraw(ServiceKey)
  Restore(ServiceKey, ServiceValue)
  /// 把依赖键恢复到提供者表中的旧值（由内核为依赖值变更生成或组件显式给出）。
  RestoreDependency(ServiceKey, ServiceValue)
  /// 撤回一次实例化：对子实例执行 O-Retire（仅内核生成）。
  RetireInstance(InstanceName)
  Custom(String)
}

/// 本撤回会写到自身绑定表的键。
pub fn written_keys(undo: Undo) -> List(ServiceKey) {
  case undo {
    Withdraw(key) -> [key]
    Restore(key, _) -> [key]
    RestoreDependency(_, _) -> []
    RetireInstance(_) -> []
    Custom(_) -> []
  }
}

/// 按一条撤回记录复原表。
pub fn apply(table: Table, undo: Undo) -> Table {
  case undo {
    Withdraw(key) -> dict.delete(table, key)
    Restore(key, value) -> dict.insert(table, key, value)
    RestoreDependency(_, _) -> table
    RetireInstance(_) -> table
    Custom(_) -> table
  }
}

/// 按栈顺序应用全部撤回记录。
pub fn apply_all(table: Table, undo_stack: List(Undo)) -> Table {
  list.fold(undo_stack, table, apply)
}
