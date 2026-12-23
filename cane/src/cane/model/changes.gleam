import cane/model/identity.{type InstanceName, type ServiceKey}
import cane/model/values.{
  type RawServiceTable, type ServiceTable, type ServiceValue,
}
import gleam/dict
import gleam/list

/// 一次迭代对状态构造的新数据（论文的 δ）：自身完整新服务表 `σ'_n`，
/// 以及声明的依赖键处在提供者服务表上构造的新值。
pub type IterationDelta {
  IterationDelta(
    service_table: ServiceTable,
    dependency_values: List(#(ServiceKey, ServiceValue)),
  )
}

/// 在已校验服务表上构造一次迭代 delta。
pub fn delta(
  service_table: ServiceTable,
  dependency_values: List(#(ServiceKey, ServiceValue)),
) -> IterationDelta {
  IterationDelta(
    service_table: service_table,
    dependency_values: dependency_values,
  )
}

/// 仅构造自身服务表变化的 delta。
pub fn table_only(service_table: ServiceTable) -> IterationDelta {
  IterationDelta(service_table: service_table, dependency_values: [])
}

/// 取回 delta 的自身服务表。
pub fn service_table(delta: IterationDelta) -> ServiceTable {
  case delta {
    IterationDelta(service_table, _) -> service_table
  }
}

/// 取回 delta 的依赖键新值列表。
pub fn dependency_values(
  delta: IterationDelta,
) -> List(#(ServiceKey, ServiceValue)) {
  case delta {
    IterationDelta(_, dependency_values) -> dependency_values
  }
}

/// 一步迭代的撤回见证，也是 undo 栈的元素。
pub type Undo {
  Withdraw(ServiceKey)
  Restore(ServiceKey, ServiceValue)
  /// 把依赖键恢复到提供者服务表中的旧值（由内核为依赖值变更生成或组件显式给出）。
  RestoreDependency(ServiceKey, ServiceValue)
  /// 撤回一次实例化：对子实例执行 O-Retire（仅内核生成）。
  RetireInstance(InstanceName)
  Custom(String)
}

/// 本撤回会写到自身服务表的键。
pub fn written_keys(undo: Undo) -> List(ServiceKey) {
  case undo {
    Withdraw(key) -> [key]
    Restore(key, _) -> [key]
    RestoreDependency(_, _) -> []
    RetireInstance(_) -> []
    Custom(_) -> []
  }
}

/// 按一条撤回记录复原原始服务表。
pub fn apply(table: RawServiceTable, undo: Undo) -> RawServiceTable {
  case undo {
    Withdraw(key) -> dict.delete(table, key)
    Restore(key, value) -> dict.insert(table, key, value)
    RestoreDependency(_, _) -> table
    RetireInstance(_) -> table
    Custom(_) -> table
  }
}

/// 按栈顺序应用全部撤回记录。
pub fn apply_all(
  table: RawServiceTable,
  undo_stack: List(Undo),
) -> RawServiceTable {
  list.fold(undo_stack, table, apply)
}
